import { afterEach, describe, expect, test } from "./e2e-part";
import {
  chmodSync,
  existsSync,
  linkSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer, type AddressInfo, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { traceReportNames, waitForNewTraceReport } from "./trace-report";
import { FX_BIN, fxChildEnv, REPO_ROOT, runFx, pinnedClientVersions } from "../evals/eval-helpers";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { closeStatusPanel, panelAuth, panelSession, readStatusPanel, showsStatusPanel, waitForStatusPanel } from "./info-panel";
import { fakeResponsesTitleDefault, TITLE_GENERATION_MARKER, shellQuote } from "./tmux-helpers";
import { firstPaintAfter } from "./render-lab/joined-stdout";
import { readWholeTape } from "./render-lab/tape";
import { tapeHoldsText } from "./tape-writes";
import { equivalentPngEncodings, solidPng } from "./fixtures/image-encoding";
import { rotateFxLogin, startFakeIssuer, storedFxLoginToken, writeFxLogin } from "./fx-login-fakes";
import { anyFxLoginStored, fxLoginCredentialPath, fxLoginStoreSnapshot, fxLoginTokensPath, oldFxRecord, signInKeyedFxLogin, storedFxLogin, storedKeyedFxLogin } from "./fx-login-store";
import { parseCompleteJsonlLines, rootSessionIds, savedText, sessionDir } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  type FakeGatewayResponse,
  fakeGatewayFinalText,
  fakeGatewayRoutedFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  lastComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  tokenPassCatalog,
  tokenPassUsedUpRouting,
  turnSettled,
} from "./tmux-helpers";
import { spawnFx } from "./fx-spawn";
import { completion } from "./fixtures/chat-completions";
import { withoutCallDetails } from "./ask-tool-calls";
import { waitForFileState, waitForPath } from "./fixtures/shared-helpers";

const HAS_TMUX = tmuxAvailable();
if (process.env.FX_REQUIRE_TMUX === "1" && !HAS_TMUX) {
  throw new Error("tmux is required for tui-auth-source-selection.test.ts");
}

const tmuxTest = test.skipIf(!HAS_TMUX);
const profileStoredKeyTmuxTest = test.skipIf(!HAS_TMUX || process.platform === "darwin");
const TIMEOUT = 30_000;
const ENV_TOKEN = "env-api-key-token";
const LOGIN_TOKEN = "fx-login-token";
const STORED_TOKEN = "stored-api-key-token";
const LOGIN_RESPONSE = "LOGIN_SOURCE_RESPONSE";
const STORED_RESPONSE = "STORED_SOURCE_RESPONSE";
const ENV_RESPONSE = "ENV_SOURCE_RESPONSE";
const RESTART_RESPONSE = "RESTART_SOURCE_RESPONSE";
const DIRECT_LOGIN_RESPONSE = "DIRECT_LOGIN_RESPONSE";
const LOGOUT_FALLBACK_RESPONSE = "LOGOUT_FALLBACK_RESPONSE";
const REFRESH_RECOVERY_RESPONSE = "REFRESH_RECOVERY_RESPONSE";
const ACQUIRED_LOGIN_TOKEN = "acquired-login-token";

function grokSubscriptionModel(id: string, contextWindow: number, efforts: string[] = []) {
  return {
    id,
    model: id,
    api_backend: "responses",
    context_window: contextWindow,
    supports_reasoning_effort: efforts.length > 0,
    reasoning_efforts: efforts.map((value) => ({ value })),
  };
}

function grokModalityModel(id: string, vision: boolean) {
  return {
    id,
    input_modalities: vision ? ["text", "image"] : ["text"],
    output_modalities: ["text"],
  };
}

function startFakeDirectUsageProvider(
  provider: "codex" | "grok",
  model: string,
  responseId: string,
  inputTokens: number,
  outputTokens: number,
) {
  let responses = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return provider === "codex"
          ? Response.json({ models: [{
            slug: model,
            visibility: "list",
            supported_in_api: true,
            supported_reasoning_levels: [{ effort: "high" }],
            additional_speed_tiers: [],
            input_modalities: ["text"],
            context_window: 272000,
          }] })
          : Response.json({ data: [grokSubscriptionModel(model, 500_000)] });
      }
      if (path === "/modalities") {
        return Response.json({ models: [grokModalityModel(model, false)] });
      }
      if (request.method === "POST") {
        const body = await request.text();
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      }
      responses += 1;
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: `${provider.toUpperCase()}_USAGE_OK` })}\n\n` +
          `data: ${JSON.stringify({ type: "response.completed", response: { id: responseId, status: "completed", usage: { input_tokens: inputTokens, output_tokens: outputTokens } } })}\n\n`,
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    get responses() { return responses; },
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    modalitiesUrl: `http://127.0.0.1:${server.port}/modalities`,
    stop() { server.stop(true); },
  };
}

function startFakeProviderCompaction(provider: "codex" | "grok") {
  const workingModel = provider === "codex" ? "gpt-5.6-sol" : "grok-4.6";
  const accessToken = provider === "codex"
    ? chatgptAccessToken()
    : "grok-compaction-token";
  const bodies: string[] = [];
  const urls: string[] = [];
  const authorizations: Array<string | null> = [];
  const modelOverrides: Array<string | null> = [];
  let workingRequests = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      urls.push(request.url);
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return provider === "codex"
          ? Response.json({ models: [
            { slug: workingModel, visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "high" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 1_050_000 },
            { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272_000 },
            { slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 128_000 },
          ] })
          : Response.json({ data: [
            grokSubscriptionModel(workingModel, 1_050_000),
          ] });
      }
      if (path === "/modalities") {
        return Response.json({ models: [
          grokModalityModel(workingModel, false),
        ] });
      }
      const body = await request.text();
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      bodies.push(body);
      authorizations.push(request.headers.get("authorization"));
      modelOverrides.push(request.headers.get("x-grok-model-override"));
      const parsed = JSON.parse(body) as { tools?: unknown[] };
      const compacting = (parsed.tools?.length ?? 0) === 0;
      if (!compacting) workingRequests += 1;
      if (!compacting && workingRequests === 3) {
        return Response.json({ error: { code: "context_length_exceeded", message: "maximum context length exceeded" } }, { status: 400 });
      }
      // The first turn reads a file before its reply, so compaction has work
      // to note and must ask this provider for the notes.
      if (!compacting && workingRequests === 1) {
        return new Response(
          `data: ${JSON.stringify({ type: "response.output_item.added", output_index: 0, item: { type: "function_call", call_id: "call_provider_facts", name: "read_file" } })}\n\n` +
            `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 0, arguments: JSON.stringify({ path: "provider-facts.txt" }) })}\n\n` +
            `data: ${JSON.stringify({ type: "response.completed", response: { id: `response-${bodies.length}`, status: "completed", usage: { input_tokens: 7, output_tokens: 3 } } })}\n\n`,
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      const text = compacting
        ? "Turn 1\nIn between: Read the saved provider facts.\nT1: read the saved provider facts"
        : workingRequests === 2 ? "SAVED_PROVIDER_FACTS ".repeat(2_000) : `${provider.toUpperCase()}_COMPACTION_CONTINUED`;
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: text })}\n\n` +
          `data: ${JSON.stringify({ type: "response.completed", response: { id: `response-${bodies.length}`, status: "completed", usage: { input_tokens: 7, output_tokens: 3 } } })}\n\n`,
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    authorizations,
    modelOverrides,
    workingModel,
    urls,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    modalitiesUrl: `http://127.0.0.1:${server.port}/modalities`,
    stop() { server.stop(true); },
  };
}

let session: TmuxSession | null = null;
let home: string | null = null;
let stderrPath: string | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
let oauth: ReturnType<typeof startFakeOAuth> | null = null;
let chatgptOauth: ReturnType<typeof startFakeChatGptOAuth> | null = null;
let creditsGateway: ReturnType<typeof startFakeCreditsGateway> | null = null;
let catcher: ReturnType<typeof startRequestCatcher> | null = null;
let codexInstance: ReturnType<typeof startFakeCodexInstance> | null = null;

afterEach(async () => {
  await session?.kill();
  session = null;
  gateway?.stop();
  gateway = null;
  oauth?.stop();
  oauth = null;
  chatgptOauth?.stop();
  chatgptOauth = null;
  creditsGateway?.stop();
  creditsGateway = null;
  catcher?.stop();
  catcher = null;
  codexInstance?.stop();
  codexInstance = null;
  if (home) rmSync(home, { recursive: true, force: true });
  home = null;
  stderrPath = null;
});

function writeSeededChatGptLogin(
  testHome: string,
  accessToken = chatgptAccessToken(),
  expiresAtMs = Date.now() + 60 * 60 * 1000,
): void {
  const fxDir = join(testHome, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = join(fxDir, "chatgpt-auth.json");
  writeFileSync(authPath, JSON.stringify({
    version: 1,
    access_token: accessToken,
    refresh_token: "chatgpt-refresh",
    expires_at_ms: expiresAtMs,
    account_id: "acct_e2e",
  }) + "\n", { mode: 0o600 });
  chmodSync(authPath, 0o600);
}

function writeSeededGrokLogin(
  testHome: string,
  accessToken: string,
  accountId = "acct_grok_e2e",
  expiresAtMs = Date.now() + 60 * 60 * 1000,
): void {
  const fxDir = join(testHome, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = join(fxDir, "grok-auth.json");
  writeFileSync(authPath, JSON.stringify({
    version: 1,
    access_token: accessToken,
    refresh_token: "grok-refresh",
    expires_at_ms: expiresAtMs,
    account_id: accountId,
  }) + "\n", { mode: 0o600 });
  chmodSync(authPath, 0o600);
}

/** Waits until `fx login` saved the login it acquired as the login store's
 * last choice, and returns it. */
async function waitForSavedLogin(testHome: string): Promise<Record<string, string | number>> {
  const deadline = Date.now() + TIMEOUT;
  while (true) {
    const saved = storedKeyedFxLogin(testHome);
    if (saved?.access_token === ACQUIRED_LOGIN_TOKEN) return saved;
    if (Date.now() > deadline) throw new Error(`fx login saved no new login in ${testHome}/.fx: ${JSON.stringify(fxLoginStoreSnapshot(testHome))}`);
    await Bun.sleep(25);
  }
}

const KEEP_TEAM_TEAMS = [
  { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
  { id: "team_456", slug: "other-team", name: "Other Team" },
];

function keptTeamPath(testHome: string): string {
  return join(testHome, ".fx", "vercel-team.json");
}

/** Runs `fx ask` on the saved login while the gateway refuses it and the
 * issuer refuses its refresh, so fx removes the login, as another fx process
 * would. */
/** The environment of an `fx ask` run on the saved fx login. */
function askEnv(
  testHome: string,
  fakeGateway: ReturnType<typeof startFakeGateway>,
  issuerUrl: string,
  tracePath = join(testHome, "ask-trace.log"),
): Record<string, string | undefined> {
  return {
    HOME: testHome,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_GATEWAY_BASE_URL: fakeGateway.baseUrl,
    FX_GATEWAY_CHAT_URL: fakeGateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${fakeGateway.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_SOUND: "0",
    FX_OAUTH_CLIENT_ID: "test-client",
    FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "auth",
  };
}

async function retireLoginWithFxAsk(
  testHome: string,
  fakeGateway: ReturnType<typeof startFakeGateway>,
  issuerUrl: string,
): Promise<void> {
  const result = await runFx(["ask", "--no-save", "Answer on my usual team."], {
    env: askEnv(testHome, fakeGateway, issuerUrl),
    timeoutMs: TIMEOUT,
  });
  expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).not.toBe(0);
  expect(anyFxLoginStored(testHome)).toBe(false);
}

/** The environment of an `fx logout` or `fx teams` run, with a trace. */
function logoutEnv(testHome: string, issuerUrl: string, tracePath: string): Record<string, string | undefined> {
  return {
    HOME: testHome,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_OAUTH_CLIENT_ID: "test-client",
    FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "auth",
  };
}

function refusingGateway(): ReturnType<typeof startDynamicFakeGateway> {
  return startDynamicFakeGateway(() => new Response(JSON.stringify({ error: { message: "token expired" } }), {
    status: 401,
    headers: { "content-type": "application/json" },
  }));
}

const LOGIN_PROVIDER_QUESTION = "Select a provider to sign in to:";

async function startFxLogin(testHome: string, testStderrPath: string, tracePath?: string): Promise<TmuxSession> {
  const login = await startFx(testHome, testStderrPath, gateway!, oauth!.issuerUrl, tracePath, {
    AI_GATEWAY_API_KEY: undefined,
  }, undefined, undefined, ["login"]);
  await chooseVercelLogin(login);
  return login;
}

/** `fx login` in a terminal first asks which provider; Enter keeps Vercel. */
async function chooseVercelLogin(login: TmuxSession): Promise<void> {
  await login.waitForPane((pane) => pane.includes(LOGIN_PROVIDER_QUESTION) && pane.includes("› 1. vercel"), TIMEOUT);
  await login.sendKeys("Enter");
}

function writeSeededFxLogin(
  testHome: string,
  expiresAtMs = Date.now() + 60 * 60 * 1000,
  issuer = "https://vercel.com",
  teamId?: string,
  fxAccount?: string,
): void {
  const fxDir = join(testHome, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = join(fxDir, "auth.json");
  const auth: Record<string, string | number> = {
    version: 1,
    issuer,
    client_id: "test-client",
    access_token: LOGIN_TOKEN,
    refresh_token: "seeded-refresh-token",
    expires_at_ms: expiresAtMs,
    scope: "openid",
    token_type: "Bearer",
  };
  if (teamId) {
    auth.team_id = teamId;
    auth.team_slug = "example-internal-team";
  }
  if (fxAccount) auth.fx_account = fxAccount;
  writeFileSync(authPath, JSON.stringify(auth) + "\n", { mode: 0o600 });
  chmodSync(authPath, 0o600);
}

/** The login `writeSeededFxLogin` seeds, saved in the login store as a new fx
 * saves it, for a test that compares the stored bytes, or changes the stored
 * login, with no old record to move first. */
function writeKeyedSeededFxLogin(
  testHome: string,
  expiresAtMs = Date.now() + 60 * 60 * 1000,
  issuer = "https://vercel.com",
  teamId?: string,
): void {
  signInKeyedFxLogin(testHome, {
    issuer,
    client_id: "test-client",
    access_token: LOGIN_TOKEN,
    refresh_token: "seeded-refresh-token",
    expires_at_ms: expiresAtMs,
    scope: "openid",
    token_type: "Bearer",
    ...(teamId ? { team_id: teamId, team_slug: "example-internal-team" } : {}),
  });
}

/** The login fx reads now: the login store's last choice, else the old record. */
function savedFxLogin(testHome: string): Record<string, string | number> {
  const saved = storedFxLogin(testHome);
  if (!saved) throw new Error(`no fx login is stored: ${JSON.stringify(fxLoginStoreSnapshot(testHome))}`);
  return saved;
}

async function startFx(
  testHome: string,
  testStderrPath: string,
  fakeGateway: ReturnType<typeof startFakeGateway>,
  oauthIssuerUrl?: string,
  tracePath?: string,
  envOverrides: Record<string, string | undefined> = {},
  cwd?: string,
  resumeId?: string,
  launchArgs: string[] = [],
): Promise<TmuxSession> {
  return TmuxSession.create({
    cmd: [FX_BIN, ...launchArgs, ...(resumeId ? ["--resume", resumeId] : [])].map(shellQuote).join(" "),
    cwd,
    env: {
      HOME: testHome,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_GATEWAY_BASE_URL: fakeGateway.baseUrl,
      FX_GATEWAY_CHAT_URL: fakeGateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${fakeGateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: oauthIssuerUrl,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: tracePath ? "auth,prompt" : undefined,
      ...envOverrides,
    },
    stderrPath: testStderrPath,
    width: 100,
    height: 30,
  });
}

function startRequestCatcher() {
  const requests: Array<{ method: string; path: string }> = [];
  const server = Bun.serve({
    hostname: "0.0.0.0",
    port: 0,
    fetch(request) {
      const url = new URL(request.url);
      requests.push({ method: request.method, path: url.pathname });
      return Response.json({ revoked: true });
    },
  });
  return {
    endpoint: `http://localhost.:${server.port}/oauth/revoke`,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

/// Waits until the credits fake has seen `count` requests.
async function waitForCreditsRequests(creditsGateway: { requests: unknown[] }, count: number) {
  const deadline = Date.now() + TIMEOUT;
  while (creditsGateway.requests.length < count && Date.now() < deadline) await Bun.sleep(25);
  expect(creditsGateway.requests).toHaveLength(count);
}

function startFakeCreditsGateway() {
  const requests: Array<{
    method: string;
    path: string;
    authorization: string | null;
  }> = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      requests.push({
        method: request.method,
        path: new URL(request.url).pathname,
        authorization: request.headers.get("authorization"),
      });
      return Response.json({ balance: "42", used: "7", plan: "pro" });
    },
  });
  return {
    url: `http://127.0.0.1:${server.port}/v1/credits`,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

// A 200 answer that starts at once and then sends one byte a second, so it is
// still arriving when fx's request limit ends.
function drippingResponse(): Response {
  return new Response(new ReadableStream({
    async pull(controller) {
      await Bun.sleep(1_000);
      controller.enqueue(new TextEncoder().encode(" "));
    },
  }));
}

type FakeTeam = {
  id: string;
  slug: string;
  name: string;
  limited?: boolean;
  limitedBy?: string[];
  saml?: { enforced: boolean };
};

function startFakeOAuth(
  accessToken: string | null,
  revocationEndpoint?: string,
  tokenExpiresIn = 3600,
  successfulTokenResponses = Number.POSITIVE_INFINITY,
  options: {
    deviceError?: string;
    rejectAllDeviceClients?: boolean;
    tokenDelayMs?: number;
    revokeDelayMs?: number;
    revokeDrip?: boolean;
    discoveryDelayMs?: number;
    teamsDelayMs?: number;
    rejectRefreshGrant?: boolean;
    /** The device code expires before the user approves it. */
    expireDeviceCode?: boolean;
    beforeRefreshResponse?: () => void | Promise<void>;
    teams?: FakeTeam[];
    /** Answers the team list with this HTTP status instead of the teams. */
    teamsStatus?: number;
    /** Holds every team list answer until it settles. */
    teamsGate?: Promise<void>;
    /** Serves the team list in pages of this size, newest first, with
     * `pagination.next` for the `until` of the next page, as /v2/teams does. */
    teamsPageSize?: number;
    /** The team list for a bearer token, so a SAML step-up can lift `limited`.
     * A promise holds the answer until it settles. */
    teamsFor?: (authorization: string | null) => FakeTeam[] | Promise<FakeTeam[]>;
    /** Each sign-in gets its own device code, and the token endpoint answers
     * authorization_pending until this approves the code, as a person does
     * in the browser. */
    approveDeviceCode?: (code: string) => boolean;
    /** Holds every device code token answer until it settles, as a token
     * request already on the wire. */
    tokenGate?: Promise<void>;
    /** Serves userinfo, as Vercel does: the account a bearer token belongs
     * to, null for a 401, or a Response to send instead, such as a 503.
     * Discovery advertises it only when set. */
    userinfo?: (authorization: string | null) => string | null | Response;
  } = {},
) {
  const providerDetail = `provider rejected ${LOGIN_TOKEN}, ${ENV_TOKEN}, and seeded-refresh-token`;
  let deviceCodes = 0;
  const requests: Array<{
    method: string;
    path: string;
    authorization: string | null;
    clientId?: string;
    grantType?: string;
    revocation?: { tokenTypeHint: string; validForm: boolean };
  }> = [];
  let tokenResponseCount = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      requests.push({
        method: request.method,
        path: url.pathname,
        authorization: request.headers.get("authorization"),
      });
      const recordedRequest = requests[requests.length - 1];
      const baseUrl = `http://127.0.0.1:${server.port}`;
      switch (url.pathname) {
        case "/.well-known/openid-configuration":
          if (options.discoveryDelayMs) await Bun.sleep(options.discoveryDelayMs);
          return Response.json({
            issuer: baseUrl,
            device_authorization_endpoint: `${baseUrl}/oauth/device`,
            token_endpoint: `${baseUrl}/oauth/token`,
            revocation_endpoint:
              revocationEndpoint ?? `${baseUrl}/oauth/revoke`,
            ...(options.userinfo ? { userinfo_endpoint: `${baseUrl}/userinfo` } : {}),
          });
        case "/userinfo": {
          const account = options.userinfo?.(request.headers.get("authorization")) ?? null;
          if (account instanceof Response) return account;
          if (account === null) return Response.json({ error: "invalid_token" }, { status: 401 });
          return Response.json({ sub: account });
        }
        case "/oauth/device": {
          const form = await request.formData();
          const clientId = form.get("client_id");
          recordedRequest.clientId = typeof clientId === "string" ? clientId : undefined;
          if (
            options.deviceError &&
            (options.rejectAllDeviceClients || clientId === "test-client")
          ) {
            return Response.json({
              error: options.deviceError,
              error_description: providerDetail,
            }, { status: 400 });
          }
          deviceCodes += 1;
          return Response.json({
            device_code: options.approveDeviceCode ? `device-code-${deviceCodes}` : "device-code",
            user_code: "TEST-CODE",
            verification_uri: `${baseUrl}/verify`,
            verification_uri_complete: `${baseUrl}/verify?code=TEST-CODE`,
            expires_in: 60,
            interval: options.approveDeviceCode ? 1 : 0,
          });
        }
        case "/oauth/token": {
          if (options.tokenDelayMs) await Bun.sleep(options.tokenDelayMs);
          const form = await request.formData();
          const clientId = form.get("client_id");
          recordedRequest.clientId = typeof clientId === "string" ? clientId : undefined;
          const grantType = form.get("grant_type");
          recordedRequest.grantType = typeof grantType === "string" ? grantType : undefined;
          if (grantType === "refresh_token") {
            await options.beforeRefreshResponse?.();
          }
          if (options.tokenGate && grantType === "urn:ietf:params:oauth:grant-type:device_code") {
            await options.tokenGate;
          }
          if (options.expireDeviceCode && grantType === "urn:ietf:params:oauth:grant-type:device_code") {
            return Response.json({ error: "expired_token" }, { status: 400 });
          }
          if (
            options.approveDeviceCode &&
            grantType === "urn:ietf:params:oauth:grant-type:device_code" &&
            !options.approveDeviceCode(String(form.get("device_code")))
          ) {
            return Response.json({ error: "authorization_pending" }, { status: 400 });
          }
          tokenResponseCount += 1;
          if (
            (options.rejectRefreshGrant && grantType === "refresh_token") ||
            accessToken === null ||
            tokenResponseCount > successfulTokenResponses
          ) {
            return Response.json({
              error: "invalid_grant",
              error_description: `rejected ${LOGIN_TOKEN} while ${ENV_TOKEN} was available`,
            }, { status: 400 });
          }
          return Response.json({
            access_token: accessToken,
            refresh_token: "acquired-refresh-token",
            expires_in: tokenExpiresIn,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
          });
        }
        case "/v2/teams":
          if (options.teamsDelayMs) await Bun.sleep(options.teamsDelayMs);
          if (options.teamsGate) await options.teamsGate;
          if (options.teamsStatus) return new Response("teams unavailable", { status: options.teamsStatus });
          if (options.teamsFor) return Response.json({ teams: await options.teamsFor(request.headers.get("authorization")) });
          if (options.teamsPageSize) {
            const all = options.teams ?? [];
            // Team i was created at (all.length - i), so the list is newest first.
            const until = Number(url.searchParams.get("until") ?? Number.POSITIVE_INFINITY);
            const rest = all.filter((_, i) => all.length - i <= until);
            const page = rest.slice(0, options.teamsPageSize);
            const last = page.length > 0 ? all.length - all.indexOf(page[page.length - 1]!) : 0;
            const next = rest.length > page.length ? last - 1 : null;
            return Response.json({ teams: page, pagination: { count: page.length, next, prev: null } });
          }
          return Response.json({ teams: options.teams ?? [] });
        case "/oauth/revoke": {
          if (options.revokeDelayMs) await Bun.sleep(options.revokeDelayMs);
          const form = await request.formData();
          const tokenTypeHint = form.get("token_type_hint");
          const token = form.get("token");
          const tokenMatchesHint =
            (tokenTypeHint === "refresh_token" &&
              (token === "seeded-refresh-token" ||
                token === "acquired-refresh-token")) ||
            (tokenTypeHint === "access_token" &&
              (token === LOGIN_TOKEN || token === accessToken));
          const validForm =
            form.get("client_id") === "test-client" && tokenMatchesHint;
          recordedRequest.revocation = {
            tokenTypeHint:
              typeof tokenTypeHint === "string" ? tokenTypeHint : "missing",
            validForm,
          };
          if (options.revokeDrip) return drippingResponse();
          return Response.json(
            !validForm ? { error: providerDetail } : { revoked: true },
            { status: !validForm ? 400 : 200 },
          );
        }
        default:
          return new Response("not found", { status: 404 });
      }
    },
  });
  return {
    issuerUrl: `http://127.0.0.1:${server.port}`,
    providerDetail,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

function chatgptAccessToken(accountId = "acct_e2e", signature = "signature"): string {
  const payload = Buffer.from(JSON.stringify({
    "https://api.openai.com/auth": { chatgpt_account_id: accountId },
  })).toString("base64url");
  return `header.${payload}.${signature}`;
}

function startFakeChatGptOAuth(
  options: {
    tokenDelayMs?: number;
    responseDelayMs?: number;
    unauthorizedResponses?: number;
    rejectRefresh?: boolean;
    beforeRefreshResponse?: () => void | Promise<void>;
    modelsResponse?: () => Promise<Response | void>;
    revokeStatus?: number;
    revokeDelayMs?: number;
    /** Holds each revocation's answer until the test settles it. */
    revokeHold?: Promise<void>;
    /** Answers a model request by its body and Authorization header instead of the default reply. */
    responsesHandler?: (body: string, authorization: string | null) => Promise<Response>;
    /** The access token a browser sign-in's code grant issues, when it differs from the saved login's. */
    codeGrantAccessToken?: string;
  } = {},
) {
  const accessToken = chatgptAccessToken();
  let responseCount = 0;
  let models = [
    { slug: "gpt-5.6-sol", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "max" }, { effort: "high" }], additional_speed_tiers: ["fast"], input_modalities: ["text", "image"], context_window: 272000 },
    { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
    { slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 128000 },
  ];
  const requests: Array<{
    method: string;
    path: string;
    authorization: string | null;
    contentType: string | null;
    body: string | null;
  }> = [];
  // The replies still out; the stop below ends them, so a held reply never stays parked.
  const pending = new Set<() => void>();
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (request) => untilStopped(pending, (async () => {
      const url = new URL(request.url);
      const body = url.pathname === "/chatgpt/responses" || url.pathname === "/chatgpt/token" ||
          url.pathname === "/oauth/revoke"
        ? await request.text()
        : null;
      if (url.pathname === "/chatgpt/responses" && body?.includes(TITLE_GENERATION_MARKER)) {
        return fakeResponsesTitleDefault();
      }
      requests.push({
        method: request.method,
        path: url.pathname,
        authorization: request.headers.get("authorization"),
        contentType: request.headers.get("content-type"),
        body,
      });
      if (url.pathname === "/oauth/revoke") {
        if (options.revokeDelayMs) await Bun.sleep(options.revokeDelayMs);
        if (options.revokeHold) await options.revokeHold;
        // OpenAI answers a revocation with an empty 200, also for a token it no longer knows.
        return new Response(null, { status: options.revokeStatus ?? 200 });
      }
      if (url.pathname === "/oauth/authorize") {
        const redirectUri = url.searchParams.get("redirect_uri");
        const state = url.searchParams.get("state");
        if (!redirectUri || !state) return new Response("invalid authorize request", { status: 400 });
        const callback = new URL(redirectUri.replace("localhost", "127.0.0.1"));
        callback.searchParams.set("code", "chatgpt-code");
        callback.searchParams.set("state", state);
        return Response.redirect(callback.toString(), 302);
      }
      if (url.pathname === "/chatgpt/token") {
        if (options.tokenDelayMs) await Bun.sleep(options.tokenDelayMs);
        const refresh = body?.includes('"grant_type":"refresh_token"') ?? false;
        if (refresh) await options.beforeRefreshResponse?.();
        if (options.rejectRefresh && refresh) {
          return Response.json({ error: { code: "refresh_token_reused" } }, { status: 401 });
        }
        return Response.json({
          access_token: refresh ? accessToken : options.codeGrantAccessToken ?? accessToken,
          refresh_token: "chatgpt-refresh",
          expires_in: 3600,
        });
      }
      if (url.pathname === "/chatgpt/models") {
        const overridden = await options.modelsResponse?.();
        return overridden ?? Response.json({ models });
      }
      if (url.pathname === "/chatgpt/responses") {
        if (options.responsesHandler) return options.responsesHandler(body ?? "", request.headers.get("authorization"));
        responseCount += 1;
        if (responseCount <= (options.unauthorizedResponses ?? 0)) {
          return Response.json(
            { error: { message: "expired ChatGPT token" } },
            { status: 401 },
          );
        }
        if (options.responseDelayMs) await Bun.sleep(options.responseDelayMs);
        return new Response(
          'data: {"type":"response.output_text.delta","delta":"CHATGPT_DIRECT_RESPONSE"}\n\n' +
            'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":4,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response("not found", { status: 404 });
    })(), "fake OAuth server stopped"),
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    accessToken,
    requests,
    env: {
      FX_TEST_CHATGPT_ISSUER_URL: baseUrl,
      FX_TEST_CHATGPT_TOKEN_URL: `${baseUrl}/chatgpt/token`,
      FX_TEST_CHATGPT_REVOKE_URL: `${baseUrl}/oauth/revoke`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${baseUrl}/chatgpt/models`,
      FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${baseUrl}/chatgpt/responses`,
    },
    baseUrl,
    /** The form of every revocation request, in arrival order. */
    revocations() {
      return requests
        .filter((request) => request.path === "/oauth/revoke")
        .map((request) => ({
          method: request.method,
          contentType: request.contentType,
          authorization: request.authorization,
          form: Object.fromEntries(new URLSearchParams(request.body ?? "")),
        }));
    },
    setModels(next: typeof models) {
      models = next;
    },
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
}

function startFakeGrokOAuth(options: {
  unauthorizedResponses?: number;
  rejectRefresh?: boolean;
  beforeRefreshResponse?: () => void | Promise<void>;
  revokeStatus?: number;
  revokeDelayMs?: number;
  revokeDrip?: boolean;
  userinfoSub?: string;
  modelsResponse?: () => Promise<Response | void>;
  /**
   * Sign in a Grok Team: its access
   * tokens name the Team in principal_type and principal_id claims, userinfo
   * refuses them, and a refresh that doesn't name the Team gets a token for
   * the person's own account.
   */
  teamPrincipalId?: string;
  /**
   * The account a refresh reply names instead of the Team: a string gives a
   * Team token for that id, and null gives a personal (non-Team) token.
   */
  refreshTeamPrincipalId?: string | null;
} = {}) {
  const team = options.teamPrincipalId;
  const teamAccessToken = (tag: string, principalId: string | undefined = team) =>
    `${Buffer.from('{"alg":"RS256"}').toString("base64url")}.` +
    `${Buffer.from(JSON.stringify({ principal_type: "Team", principal_id: principalId, jti: tag })).toString("base64url")}.${tag}`;
  const initialAccessToken = team ? teamAccessToken("grok-initial") : "grok-initial-access-token";
  const refreshedAccessToken = team ? teamAccessToken("grok-refreshed") : "grok-refreshed-access-token";
  const otherAccountAccessToken =
    options.refreshTeamPrincipalId === undefined
      ? undefined
      : options.refreshTeamPrincipalId === null
      ? "grok-personal-access-token"
      : teamAccessToken("grok-refreshed-other", options.refreshTeamPrincipalId);
  const requests: Array<{
    method: string;
    path: string;
    authorization: string | null;
    body: string | null;
    conversationId: string | null;
    tokenAuth: string | null;
    authenticateResponse: string | null;
    clientIdentifier: string | null;
    clientVersion: string | null;
    modelOverride: string | null;
    grokUserId: string | null;
    userId: string | null;
    query: string;
  }> = [];
  let tokenCalls = 0;
  let responseCalls = 0;
  let models = [
    { id: "grok-4.20", object: "model", input_modalities: ["text", "image"], output_modalities: ["text"] },
    { id: "grok-4.6", object: "model", input_modalities: ["text", "image"], output_modalities: ["text"] },
    { id: "grok-image-only", object: "model", input_modalities: ["text"], output_modalities: ["image"] },
  ];
  const allSubscriptionModels = [
    grokSubscriptionModel("grok-4.20", 1_000_000),
    grokSubscriptionModel("grok-4.6", 500_000, ["xhigh", "high", "medium", "low"]),
  ];
  let subscriptionModels = allSubscriptionModels;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const body = request.method === "POST" ? await request.text() : null;
      if (url.pathname === "/v1/responses" && body?.includes(TITLE_GENERATION_MARKER)) {
        return fakeResponsesTitleDefault();
      }
      requests.push({
        method: request.method,
        path: url.pathname,
        authorization: request.headers.get("authorization"),
        body,
        conversationId: request.headers.get("x-grok-conv-id"),
        tokenAuth: request.headers.get("x-xai-token-auth"),
        authenticateResponse: request.headers.get("x-authenticateresponse"),
        clientIdentifier: request.headers.get("x-grok-client-identifier"),
        clientVersion: request.headers.get("x-grok-client-version"),
        modelOverride: request.headers.get("x-grok-model-override"),
        grokUserId: request.headers.get("x-grok-user-id"),
        userId: request.headers.get("x-userid"),
        query: url.search,
      });
      if (url.pathname === "/oauth2/authorize") {
        const redirectUri = url.searchParams.get("redirect_uri");
        const state = url.searchParams.get("state");
        if (!redirectUri || !state || url.searchParams.get("nonce")) {
          return new Response("invalid authorize request", { status: 400 });
        }
        if (url.searchParams.get("referrer") !== "fx") {
          return new Response("missing fx referrer", { status: 400 });
        }
        const callback = new URL(redirectUri);
        callback.searchParams.set("code", "grok-code");
        callback.searchParams.set("state", state);
        return Response.redirect(callback.toString(), 302);
      }
      if (url.pathname === "/oauth2/token") {
        tokenCalls += 1;
        const form = new URLSearchParams(body ?? "");
        const refresh = form.get("grant_type") === "refresh_token";
        if (refresh) await options.beforeRefreshResponse?.();
        if (refresh && options.rejectRefresh) {
          return Response.json({ error: "invalid_grant" }, { status: 400 });
        }
        const keepsTeam = form.get("principal_type") === "Team" && form.get("principal_id") === team;
        const refreshedTo = otherAccountAccessToken ?? (team && !keepsTeam ? "grok-personal-access-token" : refreshedAccessToken);
        return Response.json({
          access_token: !refresh ? initialAccessToken : refreshedTo,
          refresh_token: refresh ? "grok-refresh-next" : "grok-refresh",
          expires_in: 3600,
        });
      }
      if (url.pathname === "/oauth2/userinfo") {
        const authorization = request.headers.get("authorization");
        if (team && (authorization === `Bearer ${initialAccessToken}` || authorization === `Bearer ${refreshedAccessToken}`)) {
          return Response.json({ error: "insufficient_scope" }, { status: 403 });
        }
        if (!authorization?.startsWith("Bearer grok-")) {
          return Response.json({ error: "unauthorized" }, { status: 401 });
        }
        return Response.json({ sub: options.userinfoSub ?? "acct_grok_e2e" });
      }
      if (url.pathname === "/oauth2/revoke") {
        if (options.revokeDelayMs) await Bun.sleep(options.revokeDelayMs);
        const form = new URLSearchParams(body ?? "");
        const valid = form.get("client_id") === "b1a00492-073a-47ea-816f-4c329264a828" &&
          (form.get("token") === "grok-refresh-next" || form.get("token") === "grok-refresh");
        if (valid && options.revokeStatus && options.revokeStatus !== 200) {
          return Response.json({ error: "revocation unavailable" }, { status: options.revokeStatus });
        }
        if (valid && options.revokeDrip) return drippingResponse();
        return Response.json(valid ? { revoked: true } : { error: "invalid" }, {
          status: valid ? 200 : 400,
        });
      }
      if (url.pathname === "/v1/language-models") {
        return Response.json({ models });
      }
      if (url.pathname === "/v1/models") {
        const overridden = await options.modelsResponse?.();
        return overridden ?? Response.json({ data: subscriptionModels });
      }
      if (url.pathname === "/v1/responses") {
        responseCalls += 1;
        if (responseCalls <= (options.unauthorizedResponses ?? 0)) {
          return Response.json({ error: { message: "expired" } }, { status: 401 });
        }
        return new Response(
          'data: {"type":"response.output_text.delta","delta":"GROK_DIRECT_RESPONSE"}\n\n' +
            'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":4,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response("not found", { status: 404 });
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    initialAccessToken,
    refreshedAccessToken,
    requests,
    tokenCalls: () => tokenCalls,
    baseUrl,
    env: {
      FX_TEST_GROK_ISSUER_URL: baseUrl,
      FX_TEST_GROK_TOKEN_URL: `${baseUrl}/oauth2/token`,
      FX_TEST_GROK_USERINFO_URL: `${baseUrl}/oauth2/userinfo`,
      FX_TEST_GROK_REVOKE_URL: `${baseUrl}/oauth2/revoke`,
      FX_TEST_XAI_GROK_MODELS_URL: `${baseUrl}/v1/models`,
      FX_TEST_XAI_GROK_MODALITIES_URL: `${baseUrl}/v1/language-models`,
      FX_TEST_XAI_GROK_RESPONSES_URL: `${baseUrl}/v1/responses`,
    },
    setModels(next: typeof models) {
      models = next;
      const visibleIds = new Set(next.map((model) => model.id));
      subscriptionModels = allSubscriptionModels.filter((model) => visibleIds.has(model.id));
    },
    stop() { server.stop(true); },
  };
}

/** Runs `args`, `fx login grok` by default, and approves its sign-in page as a browser would, or pastes `authorizationCode`. */
async function runGrokLoginWithBrowser(
  env: Record<string, string | undefined>,
  authorizationCode?: string,
  args = ["login", "grok"],
) {
  const childEnv: NodeJS.ProcessEnv = fxChildEnv();
  for (const [key, value] of Object.entries(env)) {
    if (value === undefined) delete childEnv[key];
    else childEnv[key] = value;
  }
  const proc = spawnFx(args, {
    cwd: REPO_ROOT,
    env: childEnv,
    stdio: [authorizationCode ? "pipe" : "ignore", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  proc.stdout!.on("data", (chunk: Buffer) => { stdout += chunk.toString(); });
  proc.stderr!.on("data", (chunk: Buffer) => { stderr += chunk.toString(); });
  const deadline = Date.now() + TIMEOUT;
  let authorizationUrl: string | undefined;
  while (Date.now() < deadline) {
    authorizationUrl = stdout.match(/http:\/\/127\.0\.0\.1:\d+\/oauth2\/authorize\?\S+/)?.[0];
    if (authorizationUrl) break;
    await Bun.sleep(20);
  }
  if (!authorizationUrl) {
    proc.kill("SIGTERM");
    throw new Error(`Grok login did not print an authorization URL: ${stdout}\n${stderr}`);
  }
  if (authorizationCode) {
    proc.stdin!.end(`${authorizationCode}\n`);
  } else {
    const response = await fetch(authorizationUrl, { redirect: "follow" });
    expect(response.status).toBe(200);
  }
  const code = await new Promise<number>((resolve, reject) => {
    proc.once("error", reject);
    proc.once("close", (value) => resolve(value ?? 1));
  });
  return { code, stdout, stderr };
}

async function completeDisplayedGrokLogin(
  activeSession: TmuxSession,
  fixture: ReturnType<typeof startFakeGrokOAuth>,
) {
  await completeDisplayedSubscriptionLogin(
    activeSession,
    "Authorize with Grok",
    `${fixture.baseUrl}/oauth2/authorize?`,
  );
}

async function completeDisplayedCodexLogin(
  activeSession: TmuxSession,
  fixture: ReturnType<typeof startFakeChatGptOAuth>,
) {
  await completeDisplayedSubscriptionLogin(
    activeSession,
    "Authorize with Codex",
    `${fixture.baseUrl}/oauth/authorize?`,
  );
}

const SUBSCRIPTION_LINK_POLL_INTERVAL_MS = 25;

function extractDisplayedSubscriptionLoginUrl(
  escapes: string,
  label: string,
  authorizationUrlPrefix: string,
): string | null {
  if (!escapes.includes(label)) return null;
  let searchFrom = 0;
  while (searchFrom < escapes.length) {
    const urlStart = escapes.indexOf(authorizationUrlPrefix, searchFrom);
    if (urlStart < 0) return null;
    const linkStart = escapes.lastIndexOf("\x1b]8;", urlStart);
    const urlEnd = escapes.indexOf("\x1b\\", urlStart);
    if (
      linkStart >= 0 &&
      urlEnd > urlStart &&
      escapes.indexOf("\x1b\\", linkStart) === urlEnd &&
      !/[\x00-\x1f\x7f]/.test(escapes.slice(linkStart + 4, urlStart))
    ) {
      const candidate = escapes.slice(urlStart, urlEnd);
      if (!/[\x00-\x20\x7f]/.test(candidate)) return candidate;
    }
    searchFrom = urlStart + authorizationUrlPrefix.length;
  }
  return null;
}

async function waitForDisplayedSubscriptionLoginUrl(
  activeSession: Pick<TmuxSession, "capturePaneEscapes">,
  label: string,
  authorizationUrlPrefix: string,
  timeoutMs = TIMEOUT,
  pollIntervalMs = SUBSCRIPTION_LINK_POLL_INTERVAL_MS,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    const escapes = await activeSession.capturePaneEscapes();
    const authorizationUrl = extractDisplayedSubscriptionLoginUrl(
      escapes,
      label,
      authorizationUrlPrefix,
    );
    if (authorizationUrl !== null) return authorizationUrl;
    if (Date.now() >= deadline) {
      throw new Error(`${label} hyperlink was not rendered within ${timeoutMs}ms`);
    }
    if (pollIntervalMs > 0) await Bun.sleep(pollIntervalMs);
  }
}

async function completeDisplayedSubscriptionLogin(
  activeSession: TmuxSession,
  label: string,
  authorizationUrlPrefix: string,
  expectedStatus = 200,
) {
  const authorizationUrl = await waitForDisplayedSubscriptionLoginUrl(
    activeSession,
    label,
    authorizationUrlPrefix,
    TIMEOUT,
  );
  const response = await fetch(authorizationUrl, { redirect: "follow" });
  expect(response.status).toBe(expectedStatus);
}

/** Runs `args`, `fx login codex` by default, and approves its sign-in page as a browser would. */
async function runCodexLoginWithBrowser(
  env: Record<string, string | undefined>,
  args = ["login", "codex"],
) {
  const childEnv: NodeJS.ProcessEnv = fxChildEnv();
  for (const [key, value] of Object.entries(env)) {
    if (value === undefined) delete childEnv[key];
    else childEnv[key] = value;
  }
  const proc = spawnFx(args, {
    cwd: REPO_ROOT,
    env: childEnv,
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  proc.stdout!.on("data", (chunk: Buffer) => { stdout += chunk.toString(); });
  proc.stderr!.on("data", (chunk: Buffer) => { stderr += chunk.toString(); });
  const deadline = Date.now() + TIMEOUT;
  let authorizationUrl: string | undefined;
  while (Date.now() < deadline) {
    authorizationUrl = stdout.match(/http:\/\/127\.0\.0\.1:\d+\/oauth\/authorize\?\S+/)?.[0];
    if (authorizationUrl) break;
    await Bun.sleep(20);
  }
  if (!authorizationUrl) {
    proc.kill("SIGTERM");
    throw new Error(`Codex login did not print an authorization URL: ${stdout}\n${stderr}`);
  }
  const response = await fetch(authorizationUrl, { redirect: "follow" });
  expect(response.status).toBe(200);
  const code = await new Promise<number>((resolve, reject) => {
    proc.once("error", reject);
    proc.once("close", (value) => resolve(value ?? 1));
  });
  return { code, stdout, stderr };
}

function startFakeCodexToolLoop(options: {
  responses?: Response[];
  model?: string;
  toolCallId?: string;
  toolName?: string;
  toolArguments?: object;
  finalText?: string;
  inputModalities?: string[];
} = {}) {
  const bodies: string[] = [];
  const accessToken = chatgptAccessToken("acct_tool_loop");
  const toolName = options.toolName ?? "read_file";
  const toolArguments = options.toolArguments ?? { path: "README.md" };
  const finalText = options.finalText ?? "CODEX_TOOL_LOOP_OK";
  const inputModalities = options.inputModalities ?? ["text"];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (new URL(request.url).pathname === "/models") {
        return Response.json({ models: [
          { slug: "gpt-5.6-sol", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "high" }], additional_speed_tiers: [], input_modalities: inputModalities, context_window: 272000 },
          { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
          { slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 128000 },
        ].map((model, index) => index === 0 && options.model ? { ...model, slug: options.model } : model) });
      }
      const titleBody = await request.text();
      if (titleBody.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      bodies.push(titleBody);
      if (options.responses) return options.responses.shift() ?? new Response("unexpected request", { status: 400 });
      if (bodies.length === 1) {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning"}}\n\n' +
            'data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_tool","type":"reasoning","summary":[],"encrypted_content":"opaque-tool-loop"}}\n\n' +
            `data: ${JSON.stringify({ type: "response.output_item.added", output_index: 1, item: { type: "function_call", call_id: options.toolCallId ?? "call_tool", name: toolName } })}\n\n` +
            `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 1, arguments: JSON.stringify(toolArguments) })}\n\n` +
            'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: finalText })}\n\n` +
          'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":7,"output_tokens":3}}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    stop() { server.stop(true); },
  };
}

function startFakeCodexCapacityLoop() {
  const bodies: string[] = [];
  const accessToken = chatgptAccessToken("acct_capacity_loop");
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (new URL(request.url).pathname === "/models") {
        return Response.json({ models: [
          { slug: "gpt-5.6-sol", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "high" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
          { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
        ] });
      }
      const titleBody = await request.text();
      if (titleBody.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      bodies.push(titleBody);
      const call = bodies.length;
      if (call <= 64) {
        return new Response(
          `data: ${JSON.stringify({ type: "response.output_item.added", output_index: 0, item: { type: "function_call", call_id: `call_capacity_${call}`, name: "read_file" } })}\n\n` +
            `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 0, arguments: JSON.stringify({ path: "README.md", start_line: call, line_count: 1 }) })}\n\n` +
            `data: ${JSON.stringify({ type: "response.completed", response: { id: `resp_capacity_${call}`, status: "completed", usage: { input_tokens: 5, output_tokens: 2 } } })}\n\n`,
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      const text = call === 65 ? "CODEX_CAPACITY_65_OK" : "CODEX_CAPACITY_NEXT_OK";
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: text })}\n\n` +
          `data: ${JSON.stringify({ type: "response.completed", response: { id: `resp_capacity_${call}`, status: "completed", usage: { input_tokens: 7, output_tokens: 3 } } })}\n\n`,
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    stop() { server.stop(true); },
  };
}

function startFakeGrokToolLoop(options: {
  responses?: Response[];
  model?: string;
  toolCallId?: string;
  toolName?: string;
  toolArguments?: object;
  finalText?: string;
} = {}) {
  const bodies: string[] = [];
  const accessToken = "grok-tool-loop-token";
  const toolName = options.toolName ?? "read_file";
  const toolArguments = options.toolArguments ?? { path: "README.md" };
  const finalText = options.finalText ?? "GROK_TOOL_LOOP_OK";
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return Response.json({ data: [grokSubscriptionModel(options.model ?? "grok-4.20", 1_000_000)] });
      }
      if (path === "/modalities") {
        return Response.json({ models: [grokModalityModel(options.model ?? "grok-4.20", true)] });
      }
      const titleBody = await request.text();
      if (titleBody.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      bodies.push(titleBody);
      if (options.responses) return options.responses.shift() ?? new Response("unexpected request", { status: 400 });
      if (bodies.length === 1) {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning"}}\n\n' +
            'data: {"type":"response.output_item.done","output_index":0,"item":{"id":"rs_tool","type":"reasoning","summary":[],"encrypted_content":"opaque-grok-tool-loop"}}\n\n' +
            `data: ${JSON.stringify({ type: "response.output_item.added", output_index: 1, item: { type: "function_call", call_id: options.toolCallId ?? "call_tool", name: toolName } })}\n\n` +
            `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 1, arguments: JSON.stringify(toolArguments) })}\n\n` +
            'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: finalText })}\n\n` +
          'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":7,"output_tokens":3}}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    modalitiesUrl: `http://127.0.0.1:${server.port}/modalities`,
    stop() { server.stop(true); },
  };
}

function startFakeCodexAutoReview() {
  const bodies: string[] = [];
  const accessToken = chatgptAccessToken("acct_auto_review");
  let mainRequests = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return Response.json({ models: [
          { slug: "gpt-5.6-sol", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "high" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
          { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
        ] });
      }
      const body = await request.text();
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      bodies.push(body);
      const model = (JSON.parse(body) as { model?: string }).model;
      if (model === "gpt-5.6-luna") {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_permission","name":"permission_decision"}}\n\n' +
            'data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"risk\\":\\"low\\",\\"decision\\":\\"clear\\",\\"rationale\\":\\"The user requested this harmless command.\\"}"}\n\n' +
            'data: {"type":"response.completed","response":{"id":"gen_review","status":"completed","usage":{"input_tokens":8,"output_tokens":3}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      mainRequests += 1;
      if (mainRequests === 1) {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_shell","name":"shell"}}\n\n' +
            'data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"request\\":{\\"action\\":\\"run\\",\\"command\\":\\"printf reviewed > provider-review-existing.txt\\",\\"yield_time_ms\\":30000,\\"timeout_ms\\":600000}}"}\n\n' +
            'data: {"type":"response.completed","response":{"id":"gen_main_1","status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response(
        'data: {"type":"response.output_text.delta","delta":"CODEX_AUTO_REVIEW_OK"}\n\n' +
          'data: {"type":"response.completed","response":{"id":"gen_main_2","status":"completed","usage":{"input_tokens":7,"output_tokens":3}}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    stop() { server.stop(true); },
  };
}

function startFakeGrokAutoReview() {
  const bodies: string[] = [];
  const headers: Array<{
    tokenAuth: string | null;
    authenticateResponse: string | null;
    clientIdentifier: string | null;
    clientVersion: string | null;
    modelOverride: string | null;
    grokUserId: string | null;
  }> = [];
  const accessToken = "grok-auto-review-token";
  let mainRequests = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return Response.json({ data: [grokSubscriptionModel("grok-4.20", 500_000)] });
      }
      if (path === "/modalities") {
        return Response.json({ models: [grokModalityModel("grok-4.20", false)] });
      }
      const body = await request.text();
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      headers.push({
        tokenAuth: request.headers.get("x-xai-token-auth"),
        authenticateResponse: request.headers.get("x-authenticateresponse"),
        clientIdentifier: request.headers.get("x-grok-client-identifier"),
        clientVersion: request.headers.get("x-grok-client-version"),
        modelOverride: request.headers.get("x-grok-model-override"),
        grokUserId: request.headers.get("x-grok-user-id"),
      });
      bodies.push(body);
      if (body.includes('"name":"permission_decision"')) {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_permission","name":"permission_decision"}}\n\n' +
            'data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"risk\\":\\"low\\",\\"decision\\":\\"clear\\",\\"rationale\\":\\"The user requested this harmless command.\\"}"}\n\n' +
            'data: {"type":"response.completed","response":{"id":"gen_review","status":"completed","usage":{"input_tokens":8,"output_tokens":3}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      mainRequests += 1;
      if (mainRequests === 1) {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_shell","name":"shell"}}\n\n' +
            'data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"request\\":{\\"action\\":\\"run\\",\\"command\\":\\"printf reviewed > provider-review-existing.txt\\",\\"yield_time_ms\\":30000,\\"timeout_ms\\":600000}}"}\n\n' +
            'data: {"type":"response.completed","response":{"id":"gen_main_1","status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response(
        'data: {"type":"response.output_text.delta","delta":"GROK_AUTO_REVIEW_OK"}\n\n' +
          'data: {"type":"response.completed","response":{"id":"gen_main_2","status":"completed","usage":{"input_tokens":7,"output_tokens":3}}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    headers,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    modalitiesUrl: `http://127.0.0.1:${server.port}/modalities`,
    stop() { server.stop(true); },
  };
}

function startFakeGrokResourceRecovery() {
  const accessToken = "grok-resource-limit-token";
  const bodies: string[] = [];
  let responseCalls = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return Response.json({ data: [grokSubscriptionModel("grok-4.20", 500_000)] });
      }
      if (path === "/modalities") {
        return Response.json({ models: [grokModalityModel("grok-4.20", false)] });
      }
      const titleBody = await request.text();
      if (titleBody.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      bodies.push(titleBody);
      responseCalls += 1;
      if (responseCalls === 1) {
        return new Response(
          'data: {"type":"response.output_text.delta","delta":"' +
            "x".repeat(1024 * 1024) +
            '"}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      const text = responseCalls === 2 ? "GROK_LIMIT_RECOVERED" : "GROK_AFTER_LIMIT_OK";
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: text })}\n\n` +
          'data: {"type":"response.completed","response":{"status":"completed"}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  return {
    accessToken,
    bodies,
    responsesUrl: `http://127.0.0.1:${server.port}/responses`,
    modelsUrl: `http://127.0.0.1:${server.port}/models`,
    modalitiesUrl: `http://127.0.0.1:${server.port}/modalities`,
    stop() { server.stop(true); },
  };
}

for (const provider of ["gateway", "codex", "grok"] as const) {
  tmuxTest(`pending ${provider} prompt retries repaired credential storage without changing accounts`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-prompt-storage-retry-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_STORAGE_RECOVERED")]);
    oauth = startFakeOAuth("unused-token");
    chatgptOauth = startFakeChatGptOAuth({ unauthorizedResponses: 0 });
    const grok = startFakeGrokOAuth({ unauthorizedResponses: 0 });
    try {
      writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
      writeSeededChatGptLogin(home);
      writeSeededGrokLogin(home, grok.initialAccessToken);
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
        provider,
        credential_source: "fx_login",
        models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol", grok: "grok-4.20" },
      }));
      const name = provider === "gateway" ? "auth.json" : provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json";
      const alias = join(home, "auth.alias");
      linkSync(join(home, ".fx", name), alias);
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
        FX_MODEL: undefined,
        ...chatgptOauth.env,
        ...grok.env,
      });
      await session.waitForComposer(TIMEOUT);
      const prompt = `STORAGE_RETRY_${provider}`;
      await session.sendText(prompt);
      await session.waitForPane((pane) => pane.includes(prompt) && pane.slice(pane.lastIndexOf(prompt) + prompt.length).includes("auth:"), TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback.slice(scrollback.lastIndexOf(prompt) + prompt.length)).toContain("Saved credential storage is unavailable");
      expect(gateway.requests).toHaveLength(0);
      expect(oauth.requests).toHaveLength(0);
      expect(chatgptOauth.requests).toHaveLength(0);
      expect(grok.requests).toHaveLength(0);

      unlinkSync(alias);
      await session.sendKeys("Enter");
      await session.waitForText(provider === "gateway" ? "GATEWAY_STORAGE_RECOVERED" : provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE", TIMEOUT);
      const requests = provider === "gateway" ? gateway.requests : provider === "codex"
        ? chatgptOauth.requests.filter((request) => request.path === "/chatgpt/responses")
        : grok.requests.filter((request) => request.path === "/v1/responses");
      expect(requests).toHaveLength(1);
      expect(JSON.stringify(requests[0]!.body)).toContain(prompt);
      if (provider === "gateway") {
        expect(gateway.requests[0]!.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
      } else {
        expect(gateway.requests).toHaveLength(0);
      }
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe(provider);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  }, TIMEOUT);
}


for (const provider of ["codex", "grok"] as const) {
  tmuxTest(`provider recovery switches from ${provider} after logout and preserves the fallback on restart`, async () => {
    home = mkdtempSync(join(tmpdir(), `fx-logout-fallback-${provider}-`));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText("LOGOUT_GATEWAY_RESPONSE")]);
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    try {
      writeSeededChatGptLogin(home, chatgptOauth.accessToken);
      writeSeededGrokLogin(home, grok.initialAccessToken);
      const settingsPath = join(home, ".fx", "settings.json");
      writeFileSync(settingsPath, JSON.stringify({
        provider, models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol", grok: "grok-4.6" },
      }), { mode: 0o600 });
      const env = { ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined };
      session = await startFx(home, stderrPath, gateway, undefined, undefined, env);
      await session.waitForComposer(TIMEOUT);
      const inactive = provider === "codex" ? "grok" : "codex";
      await session.sendText(`/logout ${inactive}`);
      await session.waitForText(`Signed out of ${inactive === "codex" ? "Codex" : "Grok"}.`, TIMEOUT);
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe(provider);
      const gatewaySwitches = await scrollbackCount(session, "Switched to Vercel AI Gateway");
      await session.sendText("/logout");
      await session.waitForText(`Signed out of ${provider === "codex" ? "Codex" : "Grok"}.`, TIMEOUT);
      // The fallback to the Gateway loads its catalog after the sign-out notice.
      await waitForNewScrollbackText(session, "Switched to Vercel AI Gateway", gatewaySwitches);
      await openProviderPicker(session);
      expect(await session.capturePane()).toContain("vercel · current");
      expect(existsSync(join(home, ".fx", provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json"))).toBe(false);
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("gateway");
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.sendText("Use the remaining provider.");
      await session.waitForReplyAndTurnEnd("LOGOUT_GATEWAY_RESPONSE", TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      session = null;
      session = await startFx(home, stderrPath, gateway, undefined, undefined, env);
      await session.waitForComposer(TIMEOUT);
      await openProviderPicker(session);
      expect(await session.capturePane()).toContain("vercel · current");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  }, 60_000);

  tmuxTest(`provider recovery activates ${provider} sign-in after a cancelled turn`, async () => {
    home = mkdtempSync(join(tmpdir(), `fx-cancel-login-${provider}-`));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    let release!: () => void;
    const held = new Promise<void>((resolve) => { release = resolve; });
    gateway = startFakeGateway([async () => {
      await held;
      return fakeGatewayFinalText("CANCELLED_GATEWAY_RESPONSE");
    }]);
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    try {
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Hold this request until cancelled.");
      const deadline = Date.now() + TIMEOUT;
      while (gateway.requests.length === 0) {
        if (Date.now() > deadline) throw new Error("Gateway request did not start");
        await Bun.sleep(20);
      }
      await session.sendKeys("C-c");
      await session.waitForText("What can fx do differently?", TIMEOUT);
      release();
      await openProviderPicker(session);
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      if (provider === "grok") await session.sendKeys("Down");
      await session.sendKeys("Enter");
      if (provider === "codex") await completeDisplayedCodexLogin(session, chatgptOauth);
      else await completeDisplayedGrokLogin(session, grok);
      const label = provider === "codex" ? "Codex" : "Grok";
      const outcome = await session.waitForPane(
        (pane) => pane.includes(`Switched to ${label} subscription`) ||
          pane.includes("Subscription sign-in completed, but"),
        TIMEOUT,
      );
      expect(outcome).toContain(`Switched to ${label} subscription`);
      await session.sendText("Use the subscription immediately after sign-in.");
      await session.waitForText(provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE", TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe(provider);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      release();
      grok.stop();
    }
  }, 60_000);
}

for (const gatewayState of ["absent", "rejected"] as const) {
  tmuxTest(`provider recovery uses the remaining subscription when Gateway is ${gatewayState}`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-logout-other-subscription-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], { models: () => [] });
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    try {
      writeSeededChatGptLogin(home, chatgptOauth.accessToken);
      writeSeededGrokLogin(home, grok.initialAccessToken);
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
        provider: "codex", models: { codex: "gpt-5.6-sol", grok: "grok-4.6" },
      }), { mode: 0o600 });
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined,
        AI_GATEWAY_API_KEY: gatewayState === "absent" ? undefined : ENV_TOKEN,
      });
      await session.waitForComposer(TIMEOUT);
      const grokSwitches = await scrollbackCount(session, "Switched to Grok subscription");
      await session.sendText("/logout");
      await session.waitForText("Signed out of Codex.", TIMEOUT);
      // The fallback to Grok loads its catalog after the sign-out notice.
      await waitForNewScrollbackText(session, "Switched to Grok subscription", grokSwitches);
      await openProviderPicker(session);
      expect(await session.capturePane()).toMatch(/\bgrok +· current/);
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.sendText("Use the remaining subscription.");
      await session.waitForText("GROK_DIRECT_RESPONSE", TIMEOUT);
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe("grok");
      expect(grok.requests.filter((request) => request.path === "/oauth2/token")).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  }, 60_000);
}

tmuxTest("grok fast mode sends the priority service tier", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-fast-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([], { models: () => [] });
  const grok = startFakeGrokOAuth();
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
      provider: "grok", models: { grok: "grok-4.6" },
    }), { mode: 0o600 });
    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      ...grok.env, FX_MODEL: undefined, AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Use the default tier.");
    await session.waitForText("GROK_DIRECT_RESPONSE", TIMEOUT);
    const standardRequest = grok.requests.find(
      (request) => request.path === "/v1/responses" && request.body?.includes("Use the default tier."),
    );
    expect(JSON.parse(standardRequest?.body ?? "{}").service_tier).toBeUndefined();
    // Wait for the model catalog to be ready before toggling fast mode.
    await session.sendLiteralText("/model");
    await session.sendKeys("Tab");
    await session.waitForPane(
      (pane) => pane.includes("grok-4.6") && pane.includes("grok-4.20"),
      TIMEOUT,
    );
    await session.sendKeys("Escape");
    await session.sendKeys("C-c");
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/fast");
    await session.waitForText("fast: on", TIMEOUT);
    await session.sendText("Use the priority tier.");
    await session.waitForPane(
      (pane) => pane.split("GROK_DIRECT_RESPONSE").length - 1 >= 2,
      TIMEOUT,
    );
    const directRequest = grok.requests.find(
      (request) => request.path === "/v1/responses" && request.body?.includes("Use the priority tier."),
    );
    expect(directRequest).toBeDefined();
    expect(JSON.parse(directRequest?.body ?? "{}").service_tier).toBe("priority");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    grok.stop();
  }
}, 60_000);

for (const otherProvider of ["codex", "grok"] as const) {
  tmuxTest(`default logout preserves ${otherProvider} when active fx login becomes unreadable`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-logout-active-unreadable-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth("unused-token");
    writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
    if (otherProvider === "codex") writeSeededChatGptLogin(home);
    else writeSeededGrokLogin(home, "other-grok-token");
    const otherPath = join(home, ".fx", otherProvider === "codex" ? "chatgpt-auth.json" : "grok-auth.json");
    const otherCredential = readFileSync(otherPath, "utf8");
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "gateway", credential_source: "fx_login" }));
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    // A second link makes the file that holds the login's tokens, the old
    // record fx reads in place, one fx no longer reads.
    const credentialPath = fxLoginTokensPath(home)!;
    expect(credentialPath).not.toBeNull();
    linkSync(credentialPath, join(home, "login.alias"));
    await session.sendText("/logout");
    const result = await session.waitForPane(
      (pane) => pane.includes("Signed out of fx.") || pane.includes(`Signed out of ${otherProvider === "codex" ? "Codex" : "Grok"}.`),
      TIMEOUT,
    );
    expect(result).toContain("Signed out of fx.");
    expect(readFileSync(otherPath, "utf8")).toBe(otherCredential);
    expect(existsSync(credentialPath)).toBe(false);
    expect(anyFxLoginStored(home)).toBe(false);
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);
}

tmuxTest("provider recovery stays signed out when no replacement is connected", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-logout-no-provider-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "codex", models: { codex: "gpt-5.6-sol" },
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined, AI_GATEWAY_API_KEY: undefined,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/logout");
  await session.waitForText("Signed out of Codex.", TIMEOUT);
  await openProviderPicker(session);
  const pane = await session.capturePane();
  expect(pane).not.toMatch(/\b(vercel|codex|grok|google) +· /);
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
  expect(gateway.requests).toHaveLength(0);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

async function waitForCodexRevocations(count: number): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (chatgptOauth!.revocations().length < count) {
    if (Date.now() > deadline) {
      throw new Error(`Timed out waiting for ${count} Codex revocations; saw ${chatgptOauth!.revocations().length}`);
    }
    await Bun.sleep(20);
  }
}

/** Waits until `path` is gone, as a kept sign-out's record is once revoked. */
async function waitForRemoval(path: string): Promise<void> {
  await waitForFileState(path, (state) => state === null, { timeoutMs: TIMEOUT, pollMs: 20, describe: "its removal" });
}

/** Writes a record of kept sign-outs, as `pending_revocation.zig` keeps it. */
function writeKeptSignOuts(
  testHome: string,
  file: string,
  entries: Array<Record<string, string | number>>,
  extra: Record<string, number> = {},
): string {
  const fxDir = join(testHome, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const path = join(fxDir, file);
  writeFileSync(path, JSON.stringify({ version: 1, entries, ...extra }) + "\n", { mode: 0o600 });
  chmodSync(path, 0o600);
  return path;
}

tmuxTest("/logout revokes the Codex login in the background", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-codex-logout-revoke-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "codex", models: { codex: "gpt-5.6-sol" },
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined, AI_GATEWAY_API_KEY: undefined,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/logout codex");
  await session.waitForText("Signed out of Codex.", TIMEOUT);
  await waitForCodexRevocations(1);
  expect(chatgptOauth.revocations()[0]!.form).toEqual({
    token: "chatgpt-refresh", token_type_hint: "refresh_token", client_id: CODEX_CLIENT_ID,
  });
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
  // OpenAI confirmed it, so the token kept for a retry is gone.
  await waitForRemoval(join(home, ".fx", CODEX_PENDING_FILE));
  // The answer was a 200, so no warning follows the sign-out.
  await openProviderPicker(session);
  await session.sendKeys("Escape");
  expect(await session.capturePane()).not.toContain("could not be confirmed");
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("/logout warns when OpenAI doesn't confirm the Codex revocation", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-codex-logout-revoke-failure-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth({ revokeStatus: 503 });
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "codex", models: { codex: "gpt-5.6-sol" },
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined, AI_GATEWAY_API_KEY: undefined,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/logout codex");
  await session.waitForText("Signed out of Codex.", TIMEOUT);
  await session.waitForText("could not be confirmed", TIMEOUT);
  // The pane wraps the warning, so wait for its last words.
  await session.waitForText("try again later.", TIMEOUT);
  const pane = (await session.capturePane()).replace(/\s+/g, " ");
  expect(pane).toContain(`The local Codex session was removed, but remote revocation could not be confirmed. ${RETRY_LATER}.`);
  expect(chatgptOauth.revocations()).toHaveLength(1);
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
  expect(statSync(join(home, ".fx", CODEX_PENDING_FILE)).mode & 0o777).toBe(0o600);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("the TUI revokes kept sign-outs on a worker when it starts", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-kept-sign-out-retry-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth({ revokeDelayMs: 1_000 });
  const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, [
    { saved_at_ms: Date.now() - 60_000, refresh_token: "earlier-codex-refresh" },
  ]);
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined,
  });
  // OpenAI answers a second late, and the composer does not wait for it.
  await session.waitForComposer(TIMEOUT);
  expect(chatgptOauth.revocations().length).toBeLessThanOrEqual(1);
  await waitForCodexRevocations(1);
  expect(chatgptOauth.revocations()[0]!.form).toEqual({
    token: "earlier-codex-refresh", token_type_hint: "refresh_token", client_id: CODEX_CLIENT_ID,
  });
  await waitForRemoval(pending);
  expect(await session.capturePane()).not.toContain("could not be confirmed");
  expect(await session.capturePane()).not.toContain("dropped before fx could revoke");
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("the TUI says at start that a kept sign-out record it could not read was dropped", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-kept-sign-out-unreadable-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, []);
  writeFileSync(pending, "{invalid-json");
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined,
  });
  await session.waitForComposer(TIMEOUT);
  // The pane wraps the warning, so wait for its first words.
  await session.waitForText("1 earlier sign-out was dropped", TIMEOUT);
  const pane = (await session.capturePane()).replace(/\s+/g, " ");
  expect(pane).toContain("1 earlier sign-out was dropped before fx could revoke it; it may stay active until it expires.");
  expect(pane.split("dropped before fx could revoke").length - 1).toBe(1);
  await waitForRemoval(pending);
  expect(chatgptOauth.revocations()).toHaveLength(0);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("a TUI that quits during the start retry leaves a record it did not reach for the next start to report", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-kept-sign-out-quit-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  // The Codex revocation holds the start retry until the quit, so the retry never reaches Grok.
  let releaseRevoke!: () => void;
  const options: { revokeHold?: Promise<void> } = {
    revokeHold: new Promise<void>((resolve) => { releaseRevoke = resolve; }),
  };
  chatgptOauth = startFakeChatGptOAuth(options);
  writeKeptSignOuts(home, CODEX_PENDING_FILE, [
    { saved_at_ms: Date.now() - 60_000, refresh_token: "earlier-codex-refresh" },
  ]);
  const grokPending = join(home, ".fx", "grok-revocations.json");
  writeFileSync(grokPending, "{invalid-json", { mode: 0o600 });
  const env = { ...chatgptOauth.env, FX_MODEL: undefined };
  session = await startFx(home, stderrPath, gateway, undefined, undefined, env);
  await session.waitForComposer(TIMEOUT);
  await waitForCodexRevocations(1);
  await session.sendText("/quit");
  await session.waitForSessionEnd(TIMEOUT);
  // The retry did not reach Grok, so its record is still there to report.
  expect(existsSync(grokPending)).toBe(true);

  options.revokeHold = undefined;
  releaseRevoke();
  session = await startFx(home, stderrPath, gateway, undefined, undefined, env);
  await session.waitForComposer(TIMEOUT);
  await session.waitForText("1 earlier sign-out was dropped", TIMEOUT);
  await waitForRemoval(grokPending);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("a TUI that quits during the start retry puts back the counts it took, and the next start tells their sum once", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-kept-sign-out-restore-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  // The Codex revocation holds the start retry, after it took the record's count of 2, until the quit.
  let releaseRevoke!: () => void;
  const options: { revokeHold?: Promise<void> } = {
    revokeHold: new Promise<void>((resolve) => { releaseRevoke = resolve; }),
  };
  chatgptOauth = startFakeChatGptOAuth(options);
  const codexPending = writeKeptSignOuts(home, CODEX_PENDING_FILE, [
    { saved_at_ms: Date.now() - 60_000, refresh_token: "earlier-codex-refresh" },
  ], { dropped: 2 });
  const grokPending = join(home, ".fx", "grok-revocations.json");
  writeFileSync(grokPending, "{invalid-json", { mode: 0o600 });
  const env = { ...chatgptOauth.env, FX_MODEL: undefined };
  session = await startFx(home, stderrPath, gateway, undefined, undefined, env);
  await session.waitForComposer(TIMEOUT);
  await waitForCodexRevocations(1);
  await session.sendText("/quit");
  await session.waitForSessionEnd(TIMEOUT);
  // The quit came before the TUI told the count, so `stop` put it back.
  expect(JSON.parse(readFileSync(codexPending, "utf8")).dropped).toBe(2);
  expect(existsSync(grokPending)).toBe(true);

  options.revokeHold = undefined;
  releaseRevoke();
  session = await startFx(home, stderrPath, gateway, undefined, undefined, env);
  await session.waitForComposer(TIMEOUT);
  // Codex's 2 and Grok's unreadable record, told together once.
  await session.waitForText("3 earlier sign-outs were dropped", TIMEOUT);
  await waitForRemoval(grokPending);
  const pane = (await session.capturePane()).replace(/\s+/g, " ");
  expect(pane.split("dropped before fx could revoke").length - 1).toBe(1);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("the TUI revokes kept MCP sign-outs at their servers when it starts", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-kept-mcp-sign-out-retry-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  const forms: Array<{ form: Record<string, string>; authorization: string | null }> = [];
  const authServer = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (new URL(request.url).pathname !== "/revoke") return new Response(null, { status: 404 });
      forms.push({ form: Object.fromEntries(new URLSearchParams(await request.text())), authorization: request.headers.get("authorization") });
      return new Response(null, { status: 200 });
    },
  });
  try {
    const origin = `http://127.0.0.1:${authServer.port}`;
    const pending = writeKeptSignOuts(home, "mcp-revocations.json", [{
      saved_at_ms: Date.now() - 60_000,
      refresh_token: "earlier-mcp-refresh",
      token_type_hint: "refresh_token",
      revocation_endpoint: `${origin}/revoke`,
      client_id: "mcp-client",
      client_secret: "mcp-secret",
      client_auth: "client_secret_basic",
      server_url: `${origin}/mcp`,
    }]);
    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);
    await waitForRemoval(pending);
    // Sent as the logout's own revocation was: the token and its kind in the
    // form, and the client's id and secret in the header.
    expect(forms).toEqual([{
      form: { token: "earlier-mcp-refresh", token_type_hint: "refresh_token" },
      authorization: `Basic ${Buffer.from("mcp-client:mcp-secret").toString("base64")}`,
    }]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    authServer.stop(true);
  }
}, 60_000);

tmuxTest("fx quits promptly while a Codex revocation still waits", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-codex-logout-quit-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth({ revokeDelayMs: 40_000 });
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "codex", models: { codex: "gpt-5.6-sol" },
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined, AI_GATEWAY_API_KEY: undefined,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/logout codex");
  await session.waitForText("Signed out of Codex.", TIMEOUT);
  await waitForCodexRevocations(1);
  const started = Date.now();
  await session.sendText("/quit");
  await session.waitForSessionEnd(TIMEOUT);
  // Shutdown waits up to 2 s for a revocation in flight, then cancels it.
  expect(Date.now() - started).toBeLessThan(8_000);
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
  // The cancelled revocation's token stays kept for the next retry.
  expect(statSync(join(home, ".fx", CODEX_PENDING_FILE)).mode & 0o777).toBe(0o600);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("provider recovery refuses active logout before deleting a busy subscription", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-logout-busy-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth({ responseDelayMs: 10_000 });
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  const authPath = join(home, ".fx", "chatgpt-auth.json");
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "codex", models: { codex: "gpt-5.6-sol" },
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env, FX_MODEL: undefined,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("Keep this response open.");
  const deadline = Date.now() + TIMEOUT;
  while (!chatgptOauth.requests.some((request) => request.path === "/chatgpt/responses")) {
    if (Date.now() > deadline) throw new Error("Codex request did not start");
    await Bun.sleep(20);
  }
  await session.sendText("/logout");
  const outcome = await session.waitForPane(
    (pane) => pane.includes("Sign out is unavailable until active and queued work finishes.") ||
      pane.includes("Signed out of Codex."),
    TIMEOUT,
  );
  expect(outcome).toContain("Sign out is unavailable until active and queued work finishes.");
  expect(existsSync(authPath)).toBe(true);
  await session.sendKeys("C-c");
  await session.waitForText("What can fx do differently?", TIMEOUT);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, 60_000);

tmuxTest("provider recovery validates a Gateway team after a cancelled turn", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-cancel-team-selection-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  gateway = startFakeGateway([
    async () => { await held; return fakeGatewayFinalText("CANCELLED_TEAM_RESPONSE"); },
    fakeGatewayFinalText("TEAM_AFTER_CANCEL_RESPONSE"),
  ]);
  oauth = startFakeOAuth(LOGIN_TOKEN, undefined, 3600, Infinity, {
    teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
  });
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  try {
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Hold this request until cancelled.");
    const deadline = Date.now() + TIMEOUT;
    while (gateway.requests.length === 0) {
      if (Date.now() > deadline) throw new Error("Gateway request did not start");
      await Bun.sleep(20);
    }
    await session.sendKeys("C-c");
    await session.waitForText("What can fx do differently?", TIMEOUT);
    release();
    await selectFxLoginCredential(session);
    expect(gateway.modelRequests.some((request) =>
      request.headers.get("authorization") === `Bearer ${LOGIN_TOKEN}`)).toBe(true);
    await session.sendText("Use the selected Vercel team.");
    await session.waitForText("TEAM_AFTER_CANCEL_RESPONSE", TIMEOUT);
    expect(gateway.requests.at(-1)?.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    release();
  }
}, 60_000);

tmuxTest("pending Gateway prompt waits for valid saved preferences and a repaired login", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-prompt-preference-retry-"));
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  const settingsPath = join(home, ".fx", "settings.json");
  const settings = JSON.stringify({ provider: "gateway", credential_source: "fx_login", models: { gateway: FAKE_GATEWAY_MODEL } });
  writeFileSync(settingsPath, settings);
  stderrPath = join(home, "stderr.log");
  gateway = startFakeGateway([fakeGatewayFinalText("PREFERENCE_REPAIRED")]);
  oauth = startFakeOAuth("unused-token");
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, { FX_MODEL: undefined });
  await session.waitForComposer(TIMEOUT);
  writeFileSync(settingsPath, "not-json");
  await session.sendText("PREFERENCE_RETRY_PROMPT");
  await session.waitForText("Could not load authentication settings", TIMEOUT);
  expect(gateway.requests).toHaveLength(0);

  writeFileSync(settingsPath, settings);
  await session.sendKeys("Enter");
  await session.waitForPane(
    (pane) => pane.lastIndexOf("fx needs access to Vercel AI Gateway") > pane.lastIndexOf("Could not load authentication settings"),
    TIMEOUT,
  );
  expect(gateway.requests).toHaveLength(0);
  writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
  await session.sendKeys("Enter");
  await session.waitForText("PREFERENCE_REPAIRED", TIMEOUT);
  expect(gateway.requests).toHaveLength(1);
  expect(JSON.stringify(gateway.requests[0]!.body)).toContain("PREFERENCE_RETRY_PROMPT");
  expect(gateway.requests[0]!.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
  expect(oauth.requests).toHaveLength(0);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, TIMEOUT);

test("Vercel CLI keeps an issuer authorization denial distinct from persistence failure", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-vercel-authorization-denied-"));
  oauth = startFakeOAuth("unused-token", undefined, 3600, Number.POSITIVE_INFINITY, {
    deviceError: "access_denied",
    rejectAllDeviceClients: true,
  });
  const result = await runFx(["login", "vercel"], { env: {
    HOME: home,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_OAUTH_CLIENT_ID: "test-client",
    FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
  }, timeoutMs: TIMEOUT });
  expect(result.code).toBe(1);
  expect(result.stderr).toContain("authorization denied");
  expect(result.stderr).not.toContain("Credential could not be saved");
  expect(anyFxLoginStored(home)).toBe(false);
  expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(0);
}, TIMEOUT);

/**
 * A raw TCP listener for a test that must see the bytes fx writes. It counts
 * each connection and keeps what it reads, so a request line that fx built
 * from a CR, LF, space, or DEL shows up exactly as written.
 */
async function startRawTcpListener() {
  let connections = 0;
  let received = "";
  const sockets = new Set<Socket>();
  const server = createServer((socket) => {
    connections += 1;
    sockets.add(socket);
    socket.on("data", (chunk) => {
      received += chunk.toString("latin1");
      socket.end("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    });
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => sockets.delete(socket));
  });
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => resolve());
  });
  const address = server.address() as AddressInfo;
  return {
    port: address.port,
    connections: () => connections,
    received: () => received,
    stop: () => {
      for (const socket of sockets) socket.destroy();
      server.close();
    },
  };
}

test("fx login vercel refuses a loopback device endpoint with a CR LF, space, or DEL and sends it no request", async () => {
  const rows = [
    { label: "CR LF", path: "/oauth/device\r\nX-Injected: 1" },
    { label: "space", path: "/oauth/de vice" },
    { label: "DEL", path: "/oauth/de\x7fvice" },
  ];
  const outcomes: Array<{ row: string; refused: boolean; requests: number; injectedHeader: boolean; discoveryRequests: number }> = [];
  for (const row of rows) {
    const testHome = mkdtempSync(join(tmpdir(), "fx-vercel-device-endpoint-"));
    const listener = await startRawTcpListener();
    let discoveryRequests = 0;
    const discovery = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const url = new URL(request.url);
        if (url.pathname !== "/.well-known/openid-configuration") return new Response("not found", { status: 404 });
        discoveryRequests += 1;
        return Response.json({
          issuer: url.origin,
          device_authorization_endpoint: `http://127.0.0.1:${listener.port}${row.path}`,
          token_endpoint: `http://127.0.0.1:${listener.port}/oauth/token`,
        });
      },
    });
    try {
      const result = await runFx(["login", "vercel"], {
        env: {
          HOME: testHome,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: "test-client",
          FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${discovery.port}`,
        },
        timeoutMs: TIMEOUT,
      });
      outcomes.push({
        row: row.label,
        refused: result.code !== 0 && !result.timedOut,
        requests: listener.connections(),
        injectedHeader: listener.received().includes("X-Injected"),
        discoveryRequests,
      });
    } finally {
      discovery.stop(true);
      listener.stop();
      rmSync(testHome, { recursive: true, force: true });
    }
  }
  expect(outcomes).toEqual(rows.map((row) => ({ row: row.label, refused: true, requests: 0, injectedHeader: false, discoveryRequests: 1 })));
}, TIMEOUT);

test("Vercel CLI reports a post-authorization save failure without claiming authorization was denied", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-vercel-save-failure-"));
  gateway = startFakeGateway([]);
  oauth = startFakeOAuth("new-token", undefined, 3600, Number.POSITIVE_INFINITY, {
    tokenDelayMs: 300,
    teams: [{ id: "team_fixture", slug: "fixture", name: "Fixture" }],
  });
  // The saved login is another team's: the sign-in files its own login
  // under Fixture's key, beside it.
  writeKeyedSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_old");
  const newEntryPath = join(home, ".fx", "logins", "team_fixture.json");
  const previous = fxLoginStoreSnapshot(home);
  const login = runFx(["login", "vercel"], { env: {
    HOME: home,
    AI_GATEWAY_API_KEY: ENV_TOKEN,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_OAUTH_CLIENT_ID: "test-client",
    FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  }, timeoutMs: TIMEOUT });
  const deadline = Date.now() + 10_000;
  while (!oauth.requests.some((request) => request.path === "/oauth/token") && Date.now() < deadline) await Bun.sleep(5);
  expect(oauth.requests.some((request) => request.path === "/oauth/token")).toBe(true);
  // The new login cannot be saved: a folder holds the place of its entry.
  mkdirSync(newEntryPath, { mode: 0o700 });
  writeFileSync(join(newEntryPath, "occupied"), "");
  const result = await login;
  rmSync(newEntryPath, { recursive: true, force: true });
  expect(result.code).toBe(1);
  expect(result.stderr).toContain("Credential could not be saved");
  expect(result.stderr).not.toContain("authorization denied");
  expect(result.stdout).not.toContain("Signed in");
  expect(fxLoginStoreSnapshot(home)).toEqual(previous);
  expect(gateway.requests).toHaveLength(0);
}, TIMEOUT);

tmuxTest(
  "malformed sessions and read-only locks never become missing authentication",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-auth-storage-error-kinds-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth("unused-token");
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    try {
      for (const damage of ["malformed", "lock"]) {
        writeSeededFxLogin(home, damage === "lock" ? 0 : Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
        writeSeededChatGptLogin(home);
        writeSeededGrokLogin(home, grok.initialAccessToken);
        if (damage === "malformed") {
          for (const name of ["auth.json", "chatgpt-auth.json", "grok-auth.json"]) {
            writeFileSync(join(home, ".fx", name), "not-json", { mode: 0o600 });
          }
        } else {
          for (const name of ["auth.lock", "chatgpt-auth.lock", "grok-auth.lock"]) {
            writeFileSync(join(home, ".fx", name), "");
            chmodSync(join(home, ".fx", name), 0o400);
          }
        }
        session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
          ...chatgptOauth.env,
          ...grok.env,
        });
        await session.waitForComposer(TIMEOUT);
        for (const [provider, label] of [["vercel", "Vercel AI Gateway"], ["codex", "Codex subscription"], ["grok", "Grok subscription"]]) {
          await session.sendKeys("Escape");
          await session.sendKeys("C-u");
          await openProviderPicker(session);
          await session.sendText(provider);
          if (provider === "vercel") {
            await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
            await session.sendKeys("Enter");
          }
          await session.waitForText(`${label}: Saved credential storage is unavailable`, 10_000);
          expect(await session.captureFullScrollback()).not.toContain("Waiting for authorization");
        }
        expect(oauth.requests).toHaveLength(0);
        expect(chatgptOauth.requests).toHaveLength(0);
        expect(grok.requests).toHaveLength(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.kill();
        session = null;
      }
    } finally {
      grok.stop();
    }
  },
  60_000,
);

for (const command of ["/provider", "/login"]) {
  tmuxTest(`provider picker retains type-ahead after ${command} Enter`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-provider-typeahead-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);

    await session.sendLiteral(`${command}\rcodex`);
    const prefix = command === "/login" ? "/login" : "/provider";
    await session.waitForPane(
      (pane) => pane.split("\n").some((line) => line.trim() === `┃ ${prefix} codex`) && /^\s+codex\s*$/m.test(pane),
      TIMEOUT,
    );
    await session.sendKeys("BSpace");
    await session.waitForPane(
      (pane) => pane.split("\n").some((line) => line.trim() === `┃ ${prefix} code`),
      TIMEOUT,
    );
    await session.sendKeys("Escape");
    await session.sendKeys("C-u");
    await session.sendLiteral("retained draft");
    await session.waitForText("retained draft", TIMEOUT);
    expect(gateway.requests).toHaveLength(0);
    expect(await session.captureFullScrollback()).not.toContain("Authorize with Codex");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 2);
}

tmuxTest("provider picker consumes selection keys while inventory is pending", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-provider-pending-"));
  stderrPath = join(home, "stderr.log");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  session = await startFx(home, stderrPath, gateway, undefined, undefined, chatgptOauth.env);
  await session.waitForComposer(TIMEOUT);

  await session.sendLiteral("/provider\rco\t\r");
  await session.waitForPane(
    (pane) => pane.split("\n").some((line) => line.trim() === "┃ /provider co") && /^\s+codex\s*$/m.test(pane),
    TIMEOUT,
  );
  expect(gateway.requests).toHaveLength(0);
  expect(chatgptOauth.requests).toHaveLength(0);
  await session.sendKeys("Tab");
  await session.waitForText("/provider codex", TIMEOUT);
  await session.sendKeys("Escape");
  await session.sendKeys("C-u");
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, TIMEOUT * 2);

for (const scenario of [
  { name: "bare provider", command: "/provider" },
  { name: "login alias", command: "/login" },
  { name: "typed provider query", command: "/provider " },
]) {
  tmuxTest(`first Enter reports busy provider flow for ${scenario.name}`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-provider-picker-busy-"));
    stderrPath = join(home, "stderr.log");
    let cancelled = false;
    let heartbeat: ReturnType<typeof setInterval> | undefined;
    const encoder = new TextEncoder();
    gateway = startFakeGateway([() => new Response(new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(encoder.encode('data: {"type":"text-delta","delta":"The response remains active.\\n\\n"}\n\n'));
        heartbeat = setInterval(() => controller.enqueue(encoder.encode(": keep-alive\n\n")), 100);
      },
      cancel() {
        cancelled = true;
        clearInterval(heartbeat);
      },
    }), { headers: { "content-type": "text/event-stream" } })]);
    try {
      session = await startFx(home, stderrPath, gateway);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Keep the response active while I inspect provider settings.");
      await session.waitForText("Generating", TIMEOUT);

      await session.sendText(scenario.command);
      const notice = "Provider switching is unavailable until active and queued work finishes.";
      await session.waitForText(notice, TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback.split(notice)).toHaveLength(2);
      expect(cancelled).toBe(false);
      expect(gateway.requests).toHaveLength(1);

      await session.sendKeys("C-u");
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForText("What can fx do differently?", TIMEOUT);
      await session.sendText(scenario.command.trim());
      await session.waitForPane(
        (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
        TIMEOUT,
      );
      expect(cancelled).toBe(true);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      clearInterval(heartbeat);
    }
  }, TIMEOUT * 2);
}

const GATEWAY_NO_CREDIT_BODY = JSON.stringify({
  error: {
    message: "AI Gateway requires a positive credit balance for all requests (including BYOK requests). Buy AI Gateway Credit at vercel.com.",
    type: "insufficient_funds",
  },
});

/// Starts fx on the Gateway with a saved Codex login, whose requests the
/// Gateway answers with `failures`, one each.
async function startWaitingForProviderSwitch(
  prefix: string,
  failures: Array<() => Response>,
  extraEnv: Record<string, string | undefined> = {},
  extraSettings: Record<string, unknown> = {},
): Promise<void> {
  home = mkdtempSync(join(tmpdir(), prefix));
  stderrPath = join(home, "stderr.log");
  gateway = startFakeGateway(failures);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "gateway",
    models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" },
    ...extraSettings,
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, { ...chatgptOauth.env, FX_MODEL: undefined, ...extraEnv });
  await session.waitForComposer(TIMEOUT);
}

/// Picks Codex in the open provider picker, then checks that the waiting
/// request ended with `prompt` back in the composer, and that Enter sends it
/// to Codex alone, after the `gatewayRequests` the wait came from.
async function switchToCodexAndSendAgain(prompt: string, gatewayRequests = 1): Promise<void> {
  await session!.waitForPane(
    (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
    TIMEOUT,
  );
  await session!.sendLiteral("codex");
  await session!.waitForText("/provider codex", TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText("Switched to Codex subscription", TIMEOUT);
  await session!.waitForPane((pane) => lastComposerLine(pane) === `┃ ${prompt}`, TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText("CHATGPT_DIRECT_RESPONSE", TIMEOUT);
  const scrollback = await session!.captureFullScrollback();
  expect(scrollback).not.toContain("Provider switching is unavailable");
  expect(gateway!.requests).toHaveLength(gatewayRequests);
  const codexRequests = chatgptOauth!.requests.filter((request) => request.path === "/chatgpt/responses");
  expect(codexRequests).toHaveLength(1);
  expect(JSON.stringify(codexRequests[0]!.body)).toContain(prompt);
  expect(JSON.parse(readFileSync(join(home!, ".fx", "settings.json"), "utf8")).provider).toBe("codex");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}

tmuxTest("an AI Gateway 402 out of credits offers a provider switch that sends the prompt again on the new provider", async () => {
  await startWaitingForProviderSwitch("fx-provider-no-credit-", [() => new Response(GATEWAY_NO_CREDIT_BODY, {
    status: 402,
    headers: { "content-type": "application/json" },
  })]);
  const prompt = "Answer on whichever provider has credit.";
  await session!.sendText(prompt);
  const pane = await session!.waitForText("Out of credits. What should fx do?", TIMEOUT);
  expect(pane).toContain("Switch provider");
  expect(await session!.captureFullScrollback()).toContain("AI Gateway requires a positive credit balance");
  // The third choice: retry, another model, another provider, cancel.
  await session!.sendKeys("Down");
  await session!.sendKeys("Down");
  await session!.sendKeys("Enter");
  await switchToCodexAndSendAgain(prompt);
}, TIMEOUT * 2);

tmuxTest("/provider switches while a refused request waits, without Esc, and the prompt comes back", async () => {
  await startWaitingForProviderSwitch("fx-provider-refused-wait-", [() => new Response(
    JSON.stringify({ error: { message: "unsupported parameter", type: "invalid_request_error" } }),
    { status: 400, headers: { "content-type": "application/json" } },
  )]);
  const prompt = "Answer after the provider changes.";
  await session!.sendText(prompt);
  await session!.waitForText("The provider rejected this request · press Esc", TIMEOUT);
  await session!.sendText("/provider");
  await switchToCodexAndSendAgain(prompt);
}, TIMEOUT * 2);

tmuxTest("/provider during a content-filter wait puts the prompt back and sends it on the new provider", async () => {
  // The first block and its three resends, then the wait for the person.
  const blocked = () => fakeGatewaySse([{ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } }]);
  await startWaitingForProviderSwitch("fx-provider-filter-wait-", Array.from({ length: 4 }, () => blocked));
  const prompt = "Answer after the filter blocks it.";
  await session!.sendText(prompt);
  await session!.waitForText("rephrase", TIMEOUT);
  await session!.sendText("/provider");
  await switchToCodexAndSendAgain(prompt, 4);
}, TIMEOUT * 2);

const GATEWAY_REFUSED = () => new Response(
  JSON.stringify({ error: { message: "unsupported parameter", type: "invalid_request_error" } }),
  { status: 400, headers: { "content-type": "application/json" } },
);

tmuxTest("/provider takes Tab, Right, Left, and Space while a refused request waits", async () => {
  // A custom connection, whose row takes Space without typing it.
  await startWaitingForProviderSwitch("fx-provider-keys-wait-", [GATEWAY_REFUSED], {}, {
    providers: { local: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:9/v1", auth: { type: "none" } } },
  });
  const prompt = "Answer after the picker keys.";
  await session!.sendText(prompt);
  await session!.waitForText("The provider rejected this request · press Esc", TIMEOUT);
  await session!.sendText("/provider");
  await session!.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"), TIMEOUT);
  // Right acts as Enter on the highlighted row: into vercel's methods.
  await session!.sendKeys("Right");
  await session!.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
  // Left steps back to the providers.
  await session!.sendKeys("Left");
  await session!.waitForPane((pane) => pane.includes("codex") && pane.includes("grok") && !pane.includes("api-key"), TIMEOUT);
  // Tab completes a typed provider.
  await session!.sendLiteral("ve");
  await session!.waitForText("/provider ve", TIMEOUT);
  await session!.sendKeys("Tab");
  await session!.waitForText("/provider vercel", TIMEOUT);
  // Space after a provider with more than one method goes on to them.
  await session!.sendKeys("Space");
  await session!.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
  // On a connection's row the picker takes Space, so the next key lands
  // right after the name; a Space the composer typed would sit between.
  await session!.sendKeys("C-u");
  await session!.sendText("/provider");
  await session!.waitForPane((pane) => pane.includes("local") && pane.includes("codex"), TIMEOUT);
  await session!.sendLiteral("local");
  await session!.waitForText("/provider local", TIMEOUT);
  await session!.sendKeys("Space");
  await session!.sendLiteral("Z");
  await session!.waitForPane((pane) => pane.includes("/provider localZ") || pane.includes("/provider local Z"), TIMEOUT);
  expect(await session!.capturePane()).toContain("/provider localZ");
  await session!.sendKeys("C-u");
  // None of the keys answered the wait: it never sent again.
  expect(gateway!.requests).toHaveLength(1);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, TIMEOUT * 2);

// A sign-in that /login opens during the wait shows over it, so it takes
// the keys and pastes: a pasted code goes to its masked field, never to the
// composer, where Enter could send it (RULES S3).
tmuxTest("a sign-in opened while a refused request waits takes the pasted code, and the switch puts the prompt back", async () => {
  const grok = startFakeGrokOAuth();
  try {
    await startWaitingForProviderSwitch("fx-provider-signin-wait-", [GATEWAY_REFUSED], grok.env);
    const prompt = "Answer after the Grok sign-in.";
    await session!.sendText(prompt);
    await session!.waitForText("The provider rejected this request · press Esc", TIMEOUT);
    await session!.sendText("/login");
    await session!.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"), TIMEOUT);
    await session!.sendKeys("Down");
    await session!.sendKeys("Down");
    await session!.sendKeys("Down");
    await session!.sendKeys("Enter");
    await session!.waitForText("Browser didn't return? press tab to enter a code", TIMEOUT);
    await session!.pasteText("grok-code");
    await session!.waitForPane((pane) => pane.includes("•••••••••") && pane.includes("enter submits"), TIMEOUT);
    expect(await session!.capturePane()).not.toContain("grok-code");
    // The code field below the composer has a bar too, but it is not the
    // composer, which stays empty until the switch puts the prompt back.
    expect(lastComposerLine(await session!.capturePane())).toBe("┃");
    await session!.sendKeys("Enter");
    await session!.waitForText("Switched to Grok subscription", TIMEOUT);
    await session!.waitForPane((pane) => lastComposerLine(pane) === `┃ ${prompt}`, TIMEOUT);
    const scrollback = await session!.captureFullScrollback();
    expect(scrollback).not.toContain("grok-code");
    expect(grok.tokenCalls()).toBe(1);
    // The wait ended on the switch: AI Gateway got the first request only.
    expect(gateway!.requests).toHaveLength(1);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    grok.stop();
  }
}, TIMEOUT * 2);

const GATEWAY_NO_CREDIT = () => new Response(GATEWAY_NO_CREDIT_BODY, { status: 402, headers: { "content-type": "application/json" } });

/// Starts fx on the Gateway with a saved Codex login and two instances, and
/// moves to the second, whose requests the Gateway answers with `failures`.
async function startSecondInstanceForProviderSwitch(prefix: string, failures: Array<() => Response>): Promise<void> {
  home = mkdtempSync(join(tmpdir(), prefix));
  stderrPath = join(home, "stderr.log");
  gateway = startFakeGateway(failures);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    provider: "gateway",
    models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" },
  }), { mode: 0o600 });
  session = await startFx(home, stderrPath, gateway, undefined, undefined, { ...chatgptOauth.env, FX_MODEL: undefined, FX_TEST_INSTANCES: "2" });
  await session.waitForText("fx 1/2", TIMEOUT);
  // Ctrl+X lists the open instances; the second is below the first.
  await session.sendKeys("C-x");
  await session.waitForPane((pane) => pane.includes("fx 2"), TIMEOUT);
  await session.sendKeys("Down");
  await session.sendKeys("Enter");
  await session.waitForText("fx 2/2", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
}

/// Picks "Switch provider", the third choice, on the out-of-credits question.
async function chooseSwitchProviderForCredits(): Promise<void> {
  const pane = await session!.waitForText("Out of credits. What should fx do?", TIMEOUT);
  expect(pane).toContain("Switch provider");
  await session!.sendKeys("Down");
  await session!.sendKeys("Down");
  await session!.sendKeys("Enter");
}

tmuxTest("out of credits in a second instance offers a switch that ends the wait and sends the prompt on Codex alone", async () => {
  await startSecondInstanceForProviderSwitch("fx-provider-no-credit-2of2-", [GATEWAY_NO_CREDIT]);
  const prompt = "Second instance answers on Codex.";
  await session!.sendText(prompt);
  await chooseSwitchProviderForCredits();
  await switchToCodexAndSendAgain(prompt);
}, TIMEOUT * 2);

tmuxTest("out of credits after a /fork made inside a second instance offers a switch that ends the wait and sends the prompt on Codex alone", async () => {
  const done = (text: string) => () => fakeGatewayFinalText(text);
  await startSecondInstanceForProviderSwitch("fx-provider-no-credit-fork-", [done("FORK_ONE_DONE"), done("FORK_TWO_DONE"), done("FORK_THREE_DONE"), GATEWAY_NO_CREDIT]);
  for (const [prompt, answer] of [["Fork prompt one.", "FORK_ONE_DONE"], ["Fork prompt two.", "FORK_TWO_DONE"], ["Fork prompt three.", "FORK_THREE_DONE"]] as const) {
    await session!.sendText(prompt);
    await session!.waitForText(answer, TIMEOUT);
    await session!.waitForComposer(TIMEOUT);
  }
  // Fork before the second prompt, which comes back to the composer.
  await session!.sendText("/fork");
  await session!.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
  await session!.sendKeys("Up");
  await session!.sendKeys("Up");
  await session!.sendKeys("Enter");
  const prompt = "Fork prompt two.";
  await session!.waitForPane((pane) => lastComposerLine(pane) === `┃ ${prompt}` && !pane.includes("enter fork"), TIMEOUT);
  await session!.sendKeys("Enter");
  await chooseSwitchProviderForCredits();
  await switchToCodexAndSendAgain(prompt, 4);
}, TIMEOUT * 3);

// A team pick that still prepares when the person leaves its instance ends
// there, with its notice on the screen that asked and nothing on the one shown
// next. On Codex the pick also switches to AI Gateway, so it is a provider
// switch; on AI Gateway it is a team change, which closing the team list for
// the screen change cancels.
for (const { what, provider, notice } of [
  { what: "a provider switch through a team pick", provider: "codex", notice: "Provider not changed: you left this chat before the switch finished." },
  { what: "a team change", provider: "gateway", notice: "Team not changed: you left this chat before the change finished." },
] as const) {
  tmuxTest(`leaving an instance while ${what} still prepares ends it on that instance's screen only`, async () => {
    let armed = false;
    let listAsked!: () => void;
    const asked = new Promise<void>((resolve) => (listAsked = resolve));
    let releaseList!: () => void;
    const released = new Promise<void>((resolve) => (releaseList = resolve));
    home = mkdtempSync(join(tmpdir(), "fx-team-pick-left-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    // AI Gateway's model list, held once armed: the team pick prepares until
    // the test lets it go.
    gateway = startFakeGateway([], {
      models: async () => {
        if (armed) {
          armed = false;
          listAsked();
          await released;
        }
        return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [
        { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" },
        { id: "team_beta", slug: "beta-team", name: "Beta Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_alpha");
    chatgptOauth = startFakeChatGptOAuth();
    writeSeededChatGptLogin(home);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
      provider,
      models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" },
    }), { mode: 0o600 });
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, { ...chatgptOauth.env, FX_MODEL: undefined, FX_TEST_INSTANCES: "2" });
    const enter = async (row: "Up" | "Down", label: string) => {
      await session!.sendKeys("C-x");
      await session!.waitForPane((pane) => pane.includes("fx 2"), TIMEOUT);
      await session!.sendKeys(row);
      await session!.sendKeys("Enter");
      await session!.waitForText(label, TIMEOUT);
      await session!.waitForComposer(TIMEOUT);
    };
    try {
      await session.waitForText("fx 1/2", TIMEOUT);
      await enter("Down", "fx 2/2");
      // Enter on oauth lists the teams.
      await session.sendLiteral("/provider vercel oauth");
      await session.waitForPane((pane) => pane.includes("┃ /provider vercel oauth") && /^\s+oauth/m.test(pane), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("alpha-team") && pane.includes("beta-team"), TIMEOUT);
      await session.sendLiteral("beta");
      await session.waitForPane((pane) => pane.includes("beta-team") && !pane.includes("alpha-team"), TIMEOUT);
      armed = true;
      await session.sendKeys("Enter");
      await asked;
      await enter("Up", "fx 1/2");
      releaseList();
      const first = await session.captureFullScrollback();
      expect(first).not.toContain("not changed: you left this chat");
      expect(first).not.toContain("Provider preparation cancelled");
      await enter("Down", "fx 2/2");
      const second = await session.waitForText(notice, TIMEOUT);
      expect(second).not.toContain("Provider preparation cancelled");
      expect(second).not.toContain("Switched to");
      // The pick ended, so the first instance still shows nothing of it.
      await enter("Up", "fx 1/2");
      const firstAgain = await session.captureFullScrollback();
      expect(firstAgain).not.toContain("not changed: you left this chat");
      expect(firstAgain).not.toContain("Provider preparation cancelled");
      expect(storedFxLogin(home)?.team_id).toBe("team_alpha");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } catch (err) {
      console.error(await session.captureFullScrollback());
      throw err;
    } finally {
      releaseList();
    }
  }, TIMEOUT * 3);
}

// Esc while a team pick still prepares cancels it, and the notice names what
// the person started: on Codex the pick switches to AI Gateway, so it is a
// provider switch, and the notice names Codex, which fx still uses; on AI
// Gateway it is a team change. There fx still uses the API key, which names
// no team, so the notice says only that the team is unchanged.
for (const { what, provider, notice, other } of [
  { what: "a provider switch through a team pick", provider: "codex", notice: "Provider preparation cancelled. Still using Codex subscription.", other: "Team change cancelled" },
  { what: "a team change", provider: "gateway", notice: "Team change cancelled. The current team is unchanged.", other: "Provider preparation cancelled" },
] as const) {
  tmuxTest(`Esc while ${what} still prepares says what stayed unchanged`, async () => {
    let armed = false;
    let listAsked!: () => void;
    const asked = new Promise<void>((resolve) => (listAsked = resolve));
    let releaseList!: () => void;
    const released = new Promise<void>((resolve) => (releaseList = resolve));
    home = mkdtempSync(join(tmpdir(), "fx-team-pick-esc-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    // AI Gateway's model list, held once armed: the team pick prepares until
    // the test lets it go.
    gateway = startFakeGateway([], {
      models: async () => {
        if (armed) {
          armed = false;
          listAsked();
          await released;
        }
        return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [
        { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" },
        { id: "team_beta", slug: "beta-team", name: "Beta Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_alpha");
    chatgptOauth = startFakeChatGptOAuth();
    writeSeededChatGptLogin(home);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
      provider,
      models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" },
    }), { mode: 0o600 });
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, { ...chatgptOauth.env, FX_MODEL: undefined });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteral("/provider vercel oauth");
      await session.waitForPane((pane) => pane.includes("┃ /provider vercel oauth") && /^\s+oauth/m.test(pane), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("alpha-team") && pane.includes("beta-team"), TIMEOUT);
      await session.sendLiteral("beta");
      await session.waitForPane((pane) => pane.includes("beta-team") && !pane.includes("alpha-team"), TIMEOUT);
      armed = true;
      await session.sendKeys("Enter");
      await asked;
      // The first Esc arms the cancel, and the second one cancels.
      await session.sendKeys("Escape");
      await session.sendKeys("Escape");
      const screen = await session.waitForText(notice, TIMEOUT);
      expect(screen).not.toContain(other);
      releaseList();
      expect(storedFxLogin(home)?.team_id).toBe("team_alpha");
      expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe(provider);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } catch (err) {
      console.error(await session.captureFullScrollback());
      throw err;
    } finally {
      releaseList();
    }
  }, TIMEOUT * 3);
}

tmuxTest("Enter on an empty composer still resends a content-filter wait", async () => {
  const blocked = () => fakeGatewaySse([{ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } }]);
  await startWaitingForProviderSwitch("fx-filter-enter-", [blocked, blocked, blocked, blocked, () => fakeGatewayFinalText("FILTER_ANSWERED_AFTER_ENTER")]);
  await session!.sendText("Enter resends after the filter.");
  await session!.waitForText("rephrase", TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText("FILTER_ANSWERED_AFTER_ENTER", TIMEOUT);
  expect(gateway!.requests).toHaveLength(5);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, TIMEOUT * 2);

tmuxTest("Enter on an empty composer still resends an out-of-credits wait after /provider closes", async () => {
  await startWaitingForProviderSwitch("fx-credits-enter-", [GATEWAY_NO_CREDIT, () => fakeGatewayFinalText("CREDITS_RESENT_ANSWER")]);
  await session!.sendText("The credits wait answers on Enter.");
  await chooseSwitchProviderForCredits();
  await session!.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"), TIMEOUT);
  await session!.sendKeys("Escape");
  await session!.sendKeys("C-u");
  await session!.sendKeys("Enter");
  await session!.waitForText("CREDITS_RESENT_ANSWER", TIMEOUT);
  expect(gateway!.requests).toHaveLength(2);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, TIMEOUT * 2);

tmuxTest(
  "unavailable configured credentials remain recoverable in TUI ask and ACP",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-auth-startup-failure-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([
      fakeGatewayFinalText("GATEWAY_RECOVERED_gateway"),
      fakeGatewayFinalText("GATEWAY_RECOVERED_codex"),
      fakeGatewayFinalText("GATEWAY_RECOVERED_grok"),
    ]);
    oauth = startFakeOAuth("unused-token");
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
    writeSeededChatGptLogin(home);
    writeSeededGrokLogin(home, grok.initialAccessToken);
    for (const name of ["auth.json", "chatgpt-auth.json", "grok-auth.json"]) {
      linkSync(join(home, ".fx", name), join(home, `${name}.alias`));
    }
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_MODEL: undefined,
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      ...chatgptOauth.env,
      ...grok.env,
    };
    try {
      for (const provider of ["gateway", "codex", "grok"]) {
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
          provider,
          credential_source: "fx_login",
          models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol", grok: "grok-4.20" },
        }));
        const status = await runFx(["status", "--json"], { env });
        expect(status.code).toBe(0);
        expect(JSON.parse(status.stdout).auth_help).toContain("Saved credential storage is unavailable");
        const doctor = await runFx(["doctor", "auth", "--json"], { env });
        expect(doctor.timedOut).toBe(false);
        expect(doctor.stdout).toContain("Saved credential storage is unavailable");
        const ask = await runFx(["ask", "--json", "--no-save", "do not use another account"], { env });
        expect(ask.code).toBe(1);
        expect(JSON.parse(ask.stdout).error).toBe("CredentialStorageUnavailable");
        const acp = await runFx(["acp"], {
          env,
          stdin: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } }) + "\n",
        });
        expect(acp.code).toBe(0);
        const response = acp.stdout.trim().split("\n").map((line) => JSON.parse(line)).find((message) => message.id === 1);
        expect(response.error.code).toBe(-32600);
        expect(response.error.message).toContain("Saved credential storage is unavailable");
        session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, env);
        await session.waitForComposer(TIMEOUT);
        const unavailable = await readStatusPanel(session, TIMEOUT, (panel) => panel.fields["Auth help"] !== undefined);
        expect(unavailable.fields["Auth help"]).toContain("Saved credential storage is unavailable");
        await selectEnvKeyCredential(session);
        await session.sendText("Use the working Gateway account.");
        await session.waitForText(`GATEWAY_RECOVERED_${provider}`, TIMEOUT);
        const recovered = await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
        expect(recovered.labels).not.toContain("Auth help");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.kill();
        session = null;
      }
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "browser authorization reports a failed save without activating the provider",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-auth-callback-save-failure-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_AFTER_FAILED_SIGNIN")]);
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    try {
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        ...chatgptOauth.env,
        ...grok.env,
      });
      await session.waitForComposer(TIMEOUT);
      for (const [provider, label] of [["codex", "Codex"], ["grok", "Grok"]]) {
        await openProviderPicker(session);
        await session.sendText(provider);
        await session.waitForText(`Authorize with ${label}`, TIMEOUT);
        if (provider === "codex") writeSeededChatGptLogin(home);
        else writeSeededGrokLogin(home, grok.initialAccessToken);
        const name = provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json";
        const original = join(home, ".fx", name);
        linkSync(original, join(home, `${name}.alias`));
        await completeDisplayedSubscriptionLogin(
          session,
          `Authorize with ${label}`,
          provider === "codex" ? `${chatgptOauth.baseUrl}/oauth/authorize?` : `${grok.baseUrl}/oauth2/authorize?`,
          400,
        );
        await session.waitForText(`${label} subscription: Credential could not be saved`, TIMEOUT);
        expect(await session.captureFullScrollback()).not.toContain(`Switched to ${label}`);
        expect(statSync(original).nlink).toBe(2);
        expect(readFileSync(original, "utf8")).toBe(readFileSync(join(home, `${name}.alias`), "utf8"));
        await session.waitForComposer(TIMEOUT);
      }
      await session.sendText("Use the original Gateway credential.");
      await session.waitForText("GATEWAY_AFTER_FAILED_SIGNIN", TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "all provider sign-in entries reject unavailable storage before OAuth",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-auth-storage-admission-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth("unused-token");
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
    writeSeededChatGptLogin(home);
    writeSeededGrokLogin(home, grok.initialAccessToken);
    for (const name of ["auth.json", "chatgpt-auth.json", "grok-auth.json"]) {
      linkSync(join(home, ".fx", name), join(home, `${name}.alias`));
    }
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      ...chatgptOauth.env,
      ...grok.env,
    };
    try {
      for (const provider of ["vercel", "codex", "grok"]) {
        const result = await runFx(["login", provider], { env, timeoutMs: 3000 });
        expect(result.timedOut).toBe(false);
        expect(result.code).toBe(1);
        expect(result.stderr).toContain("Saved credential storage is unavailable");
        expect(result.stdout).not.toContain("http");
      }
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, env);
      await session.waitForComposer(TIMEOUT);
      await openProviderPicker(session);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("Saved credential storage is unavailable", TIMEOUT);
      expect(await session.captureFullScrollback()).not.toContain("Sign in with Vercel");
      for (const name of ["auth.json", "chatgpt-auth.json", "grok-auth.json"]) {
        unlinkSync(join(home, `${name}.alias`));
        chmodSync(join(home, ".fx", name), 0o400);
      }
      for (const provider of ["vercel", "codex", "grok"]) {
        const result = await runFx(["login", provider], { env, timeoutMs: 3000 });
        expect(result.timedOut).toBe(false);
        expect(result.code).toBe(1);
        expect(result.stderr).toContain("Saved credential storage is unavailable");
        expect(result.stdout).not.toContain("http");
      }
      expect(oauth.requests).toHaveLength(0);
      expect(chatgptOauth.requests).toHaveLength(0);
      expect(grok.requests).toHaveLength(0);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  30_000,
);

tmuxTest(
  "unavailable saved subscriptions keep login and provider selection usable",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-auth-unavailable-subscriptions-"));
    stderrPath = join(home, "stderr.log");
    writeSeededChatGptLogin(home);
    writeSeededGrokLogin(home, "grok-initial-access-token");
    for (const name of ["chatgpt-auth.json", "grok-auth.json"]) {
      linkSync(join(home, ".fx", name), join(home, `${name}.alias`));
    }
    gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_WITH_UNAVAILABLE_SUBSCRIPTIONS")]);
    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      10_000,
    );
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("Codex subscription is unavailable");
    expect(scrollback).toContain("Grok subscription is unavailable");
    expect(scrollback).not.toContain("picker was not opened with stale data");
    await session.sendKeys("Escape");
    await session.sendKeys("C-u");
    await selectEnvKeyCredential(session);
    await session.sendText("Keep using the working Gateway credential.");
    await session.waitForText("GATEWAY_WITH_UNAVAILABLE_SUBSCRIPTIONS", TIMEOUT);
    for (const name of ["chatgpt-auth.json", "grok-auth.json"]) {
      expect(statSync(join(home, ".fx", name)).nlink).toBe(2);
    }
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

tmuxTest(
  "unavailable saved subscription reports storage failure and recovers after repair",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-auth-unavailable-signin-"));
    stderrPath = join(home, "stderr.log");
    writeSeededChatGptLogin(home);
    writeSeededGrokLogin(home, "grok-initial-access-token");
    for (const name of ["chatgpt-auth.json", "grok-auth.json"]) {
      linkSync(join(home, ".fx", name), join(home, `${name}.alias`));
    }
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth();
    const grok = startFakeGrokOAuth();
    try {
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        ...chatgptOauth.env,
        ...grok.env,
      });
      await session.waitForComposer(TIMEOUT);
      for (const [provider, label] of [["codex", "Codex"], ["grok", "Grok"]]) {
        await openProviderPicker(session);
        await session.sendText(provider);
        await session.waitForText(`${label} subscription: Saved credential storage is unavailable`, 10_000);
        const blocked = await session.captureFullScrollback();
        expect(blocked).not.toContain(`Authorize with ${label}`);
        expect(blocked).not.toContain(`Switched to ${label}`);
        await session.waitForComposer(TIMEOUT);

        const name = provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json";
        const original = join(home, ".fx", name);
        expect(statSync(original).nlink).toBe(2);
        expect(readFileSync(original, "utf8")).toBe(readFileSync(join(home, `${name}.alias`), "utf8"));
        unlinkSync(join(home, `${name}.alias`));
        await openProviderPicker(session);
        await session.sendText(provider);
        await session.waitForText(`Switched to ${label} subscription`, TIMEOUT);
        await session.sendText(`Use the saved ${label} credential.`);
        await session.waitForText(provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE", TIMEOUT);
      }
      for (const name of ["chatgpt-auth.json", "grok-auth.json"]) {
        expect(statSync(join(home, ".fx", name)).nlink).toBe(1);
      }
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "a sign-in team list with bad entries shows only the usable team and finishes the request",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-bad-teams-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
      fakeGatewayFinalText("BAD_TEAM_LIST_RESPONSE"),
    ]);
    // The refresh token is rejected, so fx opens a sign-in. One team's name
    // and another team's slug hold control characters.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "\u001b]2;NAME_TITLE\u0007Vercel Labs" },
        { id: "team_bad", slug: "\u001b[2JBAD_SLUG", name: "BAD_TEAM" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in again.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    // The team with a bad name shows under its slug; the team fx could not
    // send is left out.
    const picker = await session.waitForPane((pane) => pane.includes("› vercel-labs"), TIMEOUT);
    expect(picker).not.toContain("BAD_TEAM");
    expect(picker).not.toContain("BAD_SLUG");
    expect(picker).not.toContain("NAME_TITLE");
    await session.sendKeys("Enter");
    await session.waitForText("BAD_TEAM_LIST_RESPONSE", TIMEOUT);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a sign-in during a request starts on the team of the saved login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-keeps-team-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    // The first answer says the login expired; after the sign-in, only the
    // saved team is accepted.
    gateway = startDynamicFakeGateway(() => {
      const requests = gateway!.requests;
      const team = requests[requests.length - 1]?.headers.get("x-vercel-ai-gateway-team");
      if (requests.length > 1 && team === "team_456") return fakeGatewayFinalText("KEPT_TEAM_RESPONSE");
      return new Response(JSON.stringify({ error: { message: requests.length === 1 ? "token expired" : "not allowed for this team" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      });
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    // The saved login is on the second team of the list.
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer on my usual team.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await session.waitForText("› Other Team", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("KEPT_TEAM_RESPONSE", TIMEOUT);
    const signedIn = await session.captureFullScrollback();
    expect(signedIn).toContain("Using Vercel team Other Team (other-team).");
    expect(gateway.requests[gateway.requests.length - 1]!.headers.get("x-vercel-ai-gateway-team")).toBe("team_456");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "a typed team search draws no C1 control and still searches with it",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-search-c1-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startDynamicFakeGateway(() => {
      const requests = gateway!.requests;
      const team = requests[requests.length - 1]?.headers.get("x-vercel-ai-gateway-team");
      if (requests.length > 1 && team === "team_456") return fakeGatewayFinalText("TEAM_SEARCH_RESPONSE");
      return new Response(JSON.stringify({ error: { message: requests.length === 1 ? "token expired" : "not allowed for this team" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      });
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer on the team I search for.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    // One key at a time, as a person types, so no key reaches fx as a paste.
    for (const key of Array.from("Oth\u0085\u009b")) await session.sendLiteralText(key);
    // The search draws the letters alone, but searches with every byte typed,
    // so no team holds the two controls.
    await session.waitForPane(
      (pane) => pane.includes("Vercel team · Search: Oth\n") && pane.includes("No matching Vercel teams"),
      TIMEOUT,
    );
    const drawn = (await session.capturePaneGrid()).join("\n");
    expect(drawn).not.toContain("\u0085");
    expect(drawn).not.toContain("\u009b");

    // Each control is one character of the search: two deletes take them out.
    await session.sendKeys("BSpace");
    await session.sendKeys("BSpace");
    await session.waitForPane(
      (pane) => pane.includes("Vercel team · Search: Oth\n") && pane.includes("› Other Team"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("TEAM_SEARCH_RESPONSE", TIMEOUT);
    expect(gateway.requests[gateway.requests.length - 1]!.headers.get("x-vercel-ai-gateway-team")).toBe("team_456");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "closing the team choice after a sign-in keeps the team of the saved login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-closed-keeps-team-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startDynamicFakeGateway(() => new Response(JSON.stringify({ error: { message: "token expired" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    }));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in again.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("Vercel team · Search:"), TIMEOUT);
    // The new sign-in is saved with the team the person had.
    const saved = await waitForSavedLogin(home);
    expect(saved.access_token).toBe(ACQUIRED_LOGIN_TOKEN);
    expect(saved.team_id).toBe("team_456");
    expect(saved.team_slug).toBe("other-team");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a sign-in whose account lacks the saved team starts on the first team and saves none",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-other-account-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startDynamicFakeGateway(() => new Response(JSON.stringify({ error: { message: "token expired" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    }));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    // The saved login's team is on another account.
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_999");

    const tracePath = join(home, "trace.log");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in to another account.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await session.waitForText("› Vercel Labs", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("Vercel team · Search:"), TIMEOUT);
    const saved = await waitForSavedLogin(home);
    expect(saved.access_token).toBe(ACQUIRED_LOGIN_TOKEN);
    expect(saved.team_id ?? null).toBeNull();
    expect(saved.team_slug ?? null).toBeNull();
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("sign-in starts on the first team reason=kept_team_not_in_list");
    expect(trace).not.toContain("team_999");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "fx login marks the team of the saved login as current and keeps it on Enter",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-keeps-team-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ] });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");
    // The saved login names its team by slug only.
    const authPath = join(home, ".fx", "auth.json");
    const auth = JSON.parse(readFileSync(authPath, "utf8"));
    delete auth.team_id;
    auth.team_slug = "other-team";
    writeFileSync(authPath, JSON.stringify(auth) + "\n", { mode: 0o600 });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    }, undefined, undefined, ["login"]);
    await chooseVercelLogin(session);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    const picker = await session.waitForPane((pane) => pane.includes("› 2. Other Team (other-team) (current)"), TIMEOUT);
    expect(picker).not.toContain("Vercel Labs (vercel-labs) (current)");
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_456");
    expect(saved.team_slug).toBe("other-team");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

for (const [label, savedTeam] of [
  ["with no saved login", undefined],
  ["when the saved team is not in the list", "team_999"],
] as const) {
  tmuxTest(
    `fx login ${label} starts on the first team and marks none as current`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-login-first-team-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      gateway = startFakeGateway([]);
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ] });
      if (savedTeam) writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, savedTeam);

      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
        AI_GATEWAY_API_KEY: undefined,
      }, undefined, undefined, ["login"]);
      await chooseVercelLogin(session);
      await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
      const picker = await session.waitForPane((pane) => pane.includes("› 1. Vercel Labs (vercel-labs)"), TIMEOUT);
      expect(picker).not.toContain("(current)");
      await session.sendKeys("Enter");
      const saved = await waitForSavedLogin(home);
      expect(saved.team_id).toBe("team_123");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

tmuxTest(
  "fx login draws a team whose name is longer than 512 bytes on one line and moves over it with Down and Up",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-long-team-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // A long name once stopped the picker before it drew, and then wrapped,
    // so each arrow key drew the rows again below the old ones.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: [
      { id: "team_123", slug: "long-team", name: `Long ${"n".repeat(600)} Team` },
      { id: "team_456", slug: "other-team", name: "Other Team" },
    ] });
    // The lines under the picker's heading: one for each team, one marked.
    const pickerLines = (pane: string) =>
      pane
        .slice(pane.lastIndexOf("Gateway access may still require"))
        .split("\n")
        .slice(1)
        .map((line) => line.trimEnd())
        .filter((line) => line.length > 0);
    const expectPicked = (pane: string, picked: number) => {
      const lines = pickerLines(pane);
      expect(lines).toHaveLength(2);
      expect(lines.filter((line) => line.includes("›"))).toEqual([lines[picked - 1]!]);
      expect(lines[0]).toMatch(/ 1\. Long n+…$/);
      expect(lines[1]).toMatch(/ 2\. Other Team \(other-team\)$/);
    };

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    }, undefined, undefined, ["login"]);
    await chooseVercelLogin(session);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    expectPicked(await session.waitForPane((pane) => pickerLines(pane).some((line) => line.includes("› 1. Long nnnn")), TIMEOUT), 1);
    await session.sendKeys("Down");
    expectPicked(await session.waitForPane((pane) => pickerLines(pane).some((line) => line.includes("› 2. Other Team")), TIMEOUT), 2);
    await session.sendKeys("Up");
    expectPicked(await session.waitForPane((pane) => !pickerLines(pane).some((line) => line.includes("› 2.")), TIMEOUT), 1);
    await session.sendKeys("Down");
    expectPicked(await session.waitForPane((pane) => pickerLines(pane).some((line) => line.includes("› 2. Other Team")), TIMEOUT), 2);
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_456");
    expect(saved.team_slug).toBe("other-team");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// The first row wraps onto more lines at 50 columns: an ASCII name drawn
// 100 columns wide onto two, and a name of wide characters drawn 102
// columns wide onto three, because a line ends early when a 漢 does not
// fit. tmux wraps wide characters again in its own way at some widths;
// at 102 to 50 it agrees with other terminals.
for (const [label, name, drawCols, firstRow] of [
  ["", `Long ${"n".repeat(600)} Team`, 100, /^ {4}1\. Long n+…$/],
  [" with a wide team name", "漢".repeat(100), 102, /^ {4}1\. 漢+…$/],
] as const) tmuxTest(
  `fx login draws the team picker again in place after the terminal gets narrower${label}`,
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-narrower-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: [
      { id: "team_123", slug: "long-team", name },
      { id: "team_456", slug: "other-team", name: "Other Team" },
    ] });
    // The lines after the picker's heading, which ends "API setup.".
    const pickerLines = (pane: string) =>
      pane
        .slice(pane.lastIndexOf("API setup."))
        .split("\n")
        .slice(1)
        .map((line) => line.trimEnd())
        .filter((line) => line.length > 0);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    }, undefined, undefined, ["login"]);
    if (drawCols !== 100) await session.resizeWindow(drawCols, 30);
    await chooseVercelLogin(session);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    await session.waitForPane((pane) => pickerLines(pane).some((line) => line.includes(`› 1. ${name.slice(0, 2)}`)), TIMEOUT);
    await session.resizeWindow(50, 30);
    await session.sendKeys("Down");
    const lines = pickerLines(await session.waitForPane((pane) => pickerLines(pane).some((line) => line.includes("› 2. Other Team")), TIMEOUT));
    expect(lines).toHaveLength(2);
    expect(lines[0]).toMatch(firstRow);
    // One column a character for the ASCII name: the line leaves the last one empty.
    if (!label) expect(lines[0]!.length).toBeLessThanOrEqual(49);
    expect(lines[1]).toBe("  › 2. Other Team (other-team)");
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_456");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "fx login in a terminal asks which provider and signs in to none when the question is left",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-provider-question-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    }, undefined, undefined, ["login"]);
    const question = await session.waitForPane(
      (pane) => pane.includes(LOGIN_PROVIDER_QUESTION) && pane.includes("› 1. vercel"),
      TIMEOUT,
    );
    const rows = question.split("\n").map((line) => line.trim()).filter((line) => /^[›]?\s*\d\. /.test(line));
    expect(rows).toEqual(["› 1. vercel", "2. google", "3. codex", "4. grok"]);
    expect(question).not.toContain("Code:");

    await session.sendKeys("Down");
    await session.waitForPane((pane) => pane.includes("› 2. google"), TIMEOUT);
    await session.sendKeys("Escape");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("fx login: no provider selected\n");
    expect(anyFxLoginStored(home)).toBe(false);
  },
  60_000,
);

tmuxTest(
  "fx login in a terminal signs in to the provider picked by its number",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-provider-number-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      // Any test issuer makes the Codex sign-in listen on a free port.
      FX_TEST_CHATGPT_ISSUER_URL: oauth.issuerUrl,
    }, undefined, undefined, ["login"]);
    await session.waitForText(LOGIN_PROVIDER_QUESTION, TIMEOUT);
    await session.sendKeys("3");
    const codex = await session.waitForText("Open this URL to sign in with Codex:", TIMEOUT);
    expect(codex).not.toContain("Code:");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "fx login after another fx process removed the login starts on that login's team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-after-retire-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = refusingGateway();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");
    await retireLoginWithFxAsk(home, gateway, oauth.issuerUrl);
    const askTrace = readFileSync(join(home, "ask-trace.log"), "utf8");
    expect(askTrace).toContain("retired fx login team kept");
    expect(askTrace).not.toContain("team_456");

    session = await startFxLogin(home, stderrPath);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    const picker = await session.waitForPane((pane) => pane.includes("› 2. Other Team (other-team) (current)"), TIMEOUT);
    expect(picker).not.toContain("Vercel Labs (vercel-labs) (current)");
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_456");
    expect(saved.team_slug).toBe("other-team");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "a /login whose Vercel team list cannot load shows the notice and saves no login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-teams-failed-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teamsStatus: 500 });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    const notice = await session.waitForText("Your Vercel teams could not be loaded", TIMEOUT);
    expect(notice).toContain("The current credential is unchanged.");
    expect(oauth.requests.some((request) => request.path === "/v2/teams")).toBe(true);
    expect(anyFxLoginStored(home)).toBe(false);
    // Vercel granted the login before its team list failed: fx revokes it quietly.
    await waitForRevocations(oauth, 2);
    expect(completedRevocations(oauth)).toEqual([
      { tokenTypeHint: "refresh_token", validForm: true },
      { tokenTypeHint: "access_token", validForm: true },
    ]);
    await waitForRemoval(join(home, ".fx", "auth-revocations.json"));
    expect(await session.captureFullScrollback()).not.toContain("Signed in to Vercel.");
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a /login whose Vercel team list cannot load keeps the saved login byte for byte",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-teams-failed-kept-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    let approved = false;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teamsStatus: 500,
      approveDeviceCode: () => approved,
    });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("TEST-CODE", TIMEOUT);
    // A /login with a usable saved login lists that login's teams and does
    // not sign in again, so the saved login comes from another fx process,
    // such as `fx login` in another terminal, while this sign-in waits.
    writeKeyedSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_old");
    const before = fxLoginStoreSnapshot(home);
    approved = true;
    // The sign-in ends with a notice about the team list, saved login or not.
    const notice = await session.waitForText("Vercel teams could", TIMEOUT);
    expect(fxLoginStoreSnapshot(home)).toEqual(before);
    expect(notice).toContain("Your Vercel teams could not be loaded. The current credential is unchanged.");
    expect(oauth.requests.some((request) => request.path === "/v2/teams")).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "fx logout vercel after a removed login forgets its team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-logout-forgets-team-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = refusingGateway();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");
    await retireLoginWithFxAsk(home, gateway, oauth.issuerUrl);
    expect(existsSync(keptTeamPath(home))).toBe(true);

    const logoutTrace = join(home, "logout-trace.log");
    const logout = await runFx(["logout", "vercel"], { env: logoutEnv(home, oauth.issuerUrl, logoutTrace), timeoutMs: TIMEOUT });
    expect(logout.code, `stdout: ${logout.stdout}\nstderr: ${logout.stderr}`).toBe(0);
    expect(existsSync(keptTeamPath(home))).toBe(false);
    const trace = readFileSync(logoutTrace, "utf8");
    expect(trace).toContain("kept team forgotten reason=logout");
    expect(trace).not.toContain("team_456");

    session = await startFxLogin(home, stderrPath);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    const picker = await session.waitForPane((pane) => pane.includes("› 1. Vercel Labs (vercel-labs)"), TIMEOUT);
    expect(picker).not.toContain("(current)");
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_123");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "fx logout vercel that cannot forget the kept team still signs out, and the trace says why",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-logout-team-not-forgotten-"));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");
    // A directory where the kept team goes makes its removal fail.
    mkdirSync(keptTeamPath(home), { mode: 0o700 });
    const tracePath = join(home, "logout-trace.log");
    const logout = await runFx(["logout", "vercel"], { env: logoutEnv(home, oauth.issuerUrl, tracePath), timeoutMs: TIMEOUT });
    expect(logout.code, `stdout: ${logout.stdout}\nstderr: ${logout.stderr}`).toBe(0);
    expect(anyFxLoginStored(home)).toBe(false);
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("kept team not forgotten err=");
    expect(trace).not.toContain("kept team forgotten reason=");
  },
  60_000,
);

tmuxTest(
  "fx logout vercel with no kept team says nothing about one",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-logout-no-kept-team-"));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");
    const tracePath = join(home, "logout-trace.log");
    const logout = await runFx(["logout", "vercel"], { env: logoutEnv(home, oauth.issuerUrl, tracePath), timeoutMs: TIMEOUT });
    expect(logout.code, `stdout: ${logout.stdout}\nstderr: ${logout.stderr}`).toBe(0);
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("kept team forgotten");
    expect(trace).not.toContain("kept team not forgotten");
  },
  60_000,
);

tmuxTest(
  "fx teams that removes an expired login keeps its team, and the trace says so",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-teams-retire-keeps-team-"));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() - 60 * 1000, oauth.issuerUrl, "team_456");
    const tracePath = join(home, "teams-trace.log");
    const teams = await runFx(["teams"], { env: logoutEnv(home, oauth.issuerUrl, tracePath), timeoutMs: TIMEOUT });
    expect(teams.code, `stdout: ${teams.stdout}\nstderr: ${teams.stderr}`).not.toBe(0);
    expect(anyFxLoginStored(home)).toBe(false);
    expect(JSON.parse(readFileSync(keptTeamPath(home), "utf8"))).toEqual({ team_id: "team_456", team_slug: "example-internal-team" });
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("retired fx login team kept");
    expect(trace).not.toContain("team_456");
  },
  60_000,
);

for (const [label, contents, mode] of [
  ["holds a value that is not a team name", JSON.stringify({ team_id: "team 456;", team_slug: "other team" }), 0o600],
  ["is not JSON", "team_456\n", 0o600],
  ["is readable by other users", JSON.stringify({ team_id: "team_456", team_slug: "other-team" }), 0o644],
  ["is larger than a kept team can be", JSON.stringify({ team_id: "team_456", team_slug: "other-team", pad: "x".repeat(8192) }), 0o600],
] as const) {
  tmuxTest(
    `fx login ignores a kept team file that ${label}`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-login-bad-kept-team-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const tracePath = join(home, "trace.log");
      gateway = startFakeGateway([]);
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: KEEP_TEAM_TEAMS });
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(keptTeamPath(home), contents, { mode });
      chmodSync(keptTeamPath(home), mode);

      session = await startFxLogin(home, stderrPath, tracePath);
      await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
      const picker = await session.waitForPane((pane) => pane.includes("› 1. Vercel Labs (vercel-labs)"), TIMEOUT);
      expect(picker).not.toContain("(current)");
      await session.sendKeys("Enter");
      const saved = await waitForSavedLogin(home);
      expect(saved.team_id).toBe("team_123");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("kept team ignored reason=");
      expect(trace).toContain("sign-in starts on the first team reason=no_known_team");
      expect(trace).not.toContain("team_456");
      expect(trace).not.toContain("other-team");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

tmuxTest(
  "a removed login whose team cannot be kept is still removed, and the trace says why",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-retire-team-not-kept-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = refusingGateway();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_456");
    // A directory where the kept team goes makes its write fail.
    mkdirSync(keptTeamPath(home), { mode: 0o700 });
    const tracePath = join(home, "trace.log");
    const result = await runFx(["ask", "--no-save", "Answer on my usual team."], {
      env: askEnv(home, gateway, oauth.issuerUrl, tracePath),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).not.toBe(0);
    expect(anyFxLoginStored(home)).toBe(false);
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("retired fx login team not kept err=");
    expect(trace).not.toContain("other-team");
  },
  60_000,
);

tmuxTest(
  "fx processes that remove the same login at once keep one valid team",
  async () => {
    for (let round = 0; round < 5; round++) {
      const roundHome = mkdtempSync(join(tmpdir(), "fx-retire-at-once-"));
      const roundGateway = refusingGateway();
      const roundOauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
      try {
        writeSeededFxLogin(roundHome, Date.now() + 60 * 60 * 1000, roundOauth.issuerUrl, "team_456");
        const env = askEnv(roundHome, roundGateway, roundOauth.issuerUrl);
        const runs = await Promise.all([0, 1, 2].map(() => runFx(["ask", "--no-save", "Answer on my usual team."], { env, timeoutMs: TIMEOUT })));
        for (const run of runs) expect(run.code, `round ${round}: ${run.stderr}`).not.toBe(0);
        expect(anyFxLoginStored(roundHome)).toBe(false);
        expect(JSON.parse(readFileSync(keptTeamPath(roundHome), "utf8"))).toEqual({
          team_id: "team_456",
          team_slug: "example-internal-team",
        });
        expect(readdirSync(join(roundHome, ".fx")).filter((name) => name.startsWith(".vercel-team.json"))).toEqual([]);
      } finally {
        roundGateway.stop();
        roundOauth.stop();
        rmSync(roundHome, { recursive: true, force: true });
      }
    }
  },
  180_000,
);

tmuxTest(
  "fx teams marks no team current when the login's team is not in the list",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-teams-no-current-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_999");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    }, undefined, undefined, ["teams"]);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    const picker = await session.waitForPane((pane) => pane.includes("› 1. Vercel Labs (vercel-labs)"), TIMEOUT);
    expect(picker).not.toContain("(current)");
    await session.sendKeys("Enter");
    const deadline = Date.now() + TIMEOUT;
    while (storedKeyedFxLogin(home)?.team_id !== "team_123" && Date.now() < deadline) await Bun.sleep(25);
    expect(savedFxLogin(home).team_id).toBe("team_123");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "fx login prefers the saved login's team to a kept team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-saved-over-kept-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: KEEP_TEAM_TEAMS });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    writeFileSync(keptTeamPath(home), JSON.stringify({ team_id: "team_456", team_slug: "other-team" }), { mode: 0o600 });

    session = await startFxLogin(home, stderrPath);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    const picker = await session.waitForPane((pane) => pane.includes("› 1. Vercel Labs (vercel-labs) (current)"), TIMEOUT);
    expect(picker).not.toContain("Other Team (other-team) (current)");
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_123");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a removed login without a team removes the kept team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-retire-no-team-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = refusingGateway();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
    // A login without a team sends no request, so it has expired: fx refreshes
    // it first, and the issuer refuses.
    writeSeededFxLogin(home, Date.now() - 60 * 1000, oauth.issuerUrl, "team_456");
    const authPath = join(home, ".fx", "auth.json");
    const auth = JSON.parse(readFileSync(authPath, "utf8"));
    delete auth.team_id;
    delete auth.team_slug;
    writeFileSync(authPath, JSON.stringify(auth) + "\n", { mode: 0o600 });
    writeFileSync(keptTeamPath(home), JSON.stringify({ team_id: "team_456", team_slug: "other-team" }), { mode: 0o600 });
    await retireLoginWithFxAsk(home, gateway, oauth.issuerUrl);
    expect(existsSync(keptTeamPath(home))).toBe(false);
    const askTrace = readFileSync(join(home, "ask-trace.log"), "utf8");
    expect(askTrace).toContain("kept team forgotten reason=retired_login_has_no_team");
    expect(askTrace).not.toContain("team_456");

    session = await startFxLogin(home, stderrPath);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    const picker = await session.waitForPane((pane) => pane.includes("› 1. Vercel Labs (vercel-labs)"), TIMEOUT);
    expect(picker).not.toContain("(current)");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "a removed login without a team that cannot forget the kept team is still removed, and the trace says why",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-retire-no-team-not-forgotten-"));
    gateway = refusingGateway();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { rejectRefreshGrant: true, teams: KEEP_TEAM_TEAMS });
    // An expired login without a team: fx refreshes it first, and the issuer
    // refuses.
    writeSeededFxLogin(home, Date.now() - 60 * 1000, oauth.issuerUrl, "team_456");
    const authPath = join(home, ".fx", "auth.json");
    const auth = JSON.parse(readFileSync(authPath, "utf8"));
    delete auth.team_id;
    delete auth.team_slug;
    writeFileSync(authPath, JSON.stringify(auth) + "\n", { mode: 0o600 });
    // A directory where the kept team goes makes its removal fail.
    mkdirSync(keptTeamPath(home), { mode: 0o700 });
    await retireLoginWithFxAsk(home, gateway, oauth.issuerUrl);
    const askTrace = readFileSync(join(home, "ask-trace.log"), "utf8");
    expect(askTrace).toContain("kept team not forgotten reason=retired_login_has_no_team err=");
    expect(askTrace).not.toContain("retired fx login team not kept");
  },
  60_000,
);

tmuxTest(
  "fx login starts on a kept team saved by its slug only",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-login-kept-slug-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: KEEP_TEAM_TEAMS });
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(keptTeamPath(home), JSON.stringify({ team_slug: "other-team" }), { mode: 0o600 });

    session = await startFxLogin(home, stderrPath);
    await session.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    await session.waitForPane((pane) => pane.includes("› 2. Other Team (other-team) (current)"), TIMEOUT);
    await session.sendKeys("Enter");
    const saved = await waitForSavedLogin(home);
    expect(saved.team_id).toBe("team_456");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "an expired login during a request opens sign-in and finishes the request",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-recovery-sign-in-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
      fakeGatewayFinalText("SIGNED_IN_RECOVERY_RESPONSE"),
    ], {
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({ balance: "12.50", token_pass: null });
      },
    });
    // The refresh token is rejected, so only a new sign-in can help.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in again.");
    // fx opens the sign-in on its own; the fake approves the device code at
    // once, so the team choice comes next.
    const waiting = await session.waitForPane(
      (pane) => pane.includes("Choose a team to finish setup"),
      TIMEOUT,
    );
    expect(waiting).toContain("Sign-in expired · waiting");
    expect(gateway.requests).toHaveLength(1);
    // The team list shows while the request waits.
    await session.waitForText("› Vercel Labs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("SIGNED_IN_RECOVERY_RESPONSE", TIMEOUT);
    // The login was already on this team, so nothing changed.
    const signedIn = await session.captureFullScrollback();
    expect(signedIn).toContain("Using Vercel team Vercel Labs (vercel-labs).");
    expect(signedIn).not.toContain("auth: Using Vercel team");
    expect(signedIn).toContain("Get Vercel Token Pass for $5 a month, or Token Pass Plus for $20 a month.");
    // The link sits behind the name, so the address never shows.
    expect(signedIn).not.toContain("vercel.com/get/token-pass");
    expect(signedIn).not.toContain("Preparing Vercel AI Gateway");
    expect(signedIn).not.toContain("Changed Vercel team");

    expect(gateway.requests).toHaveLength(2);
    expect(gateway.requests[0]?.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
    expect(gateway.requests[1]?.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a gateway 401 after a refresh that works retries with the login instead of opening sign-in",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-refused-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const traceDir = join(home, "tmp");
    mkdirSync(traceDir, { recursive: true });
    // The refusal names the token it was sent, which fx must not show.
    const refused = () => {
      const sent = gateway!.requests[gateway!.requests.length - 1]!.headers.get("authorization") ?? "";
      return new Response(JSON.stringify({
        error: { message: `GATEWAY_REFUSED_FOR_TEST ${sent.replace(/^Bearer /, "")}`, type: "authentication_error" },
      }), { status: 401, headers: { "content-type": "application/json" } });
    };
    // The first request and its replay after a working refresh are refused;
    // the gateway takes the same login on the next try.
    gateway = startFakeGateway([refused, refused, fakeGatewayFinalText("REFUSED_LOGIN_RECOVERY_RESPONSE")]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      TMPDIR: traceDir,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer once the gateway takes my login.");
    const waiting = await session.waitForPane(
      (pane) => pane.includes("Gateway refused the login"),
      TIMEOUT,
    );
    expect(waiting).not.toContain("Sign-in expired");
    await session.waitForText("REFUSED_LOGIN_RECOVERY_RESPONSE", TIMEOUT);

    // The gateway's own reason was on screen, without the token it named.
    const transcript = await session.captureFullScrollback();
    expect(transcript).toContain("GATEWAY_REFUSED_FOR_TEST");
    expect(transcript).not.toContain(LOGIN_TOKEN);
    expect(transcript).not.toContain(ACQUIRED_LOGIN_TOKEN);
    expect(transcript).not.toContain("Sign in with Vercel");
    expect(gateway.requests).toHaveLength(3);
    expect(gateway.requests[0]?.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
    expect(gateway.requests[1]?.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(gateway.requests[2]?.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    // One forced refresh, and no sign-in.
    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(0);

    // The trace's network record names the gateway's reason, without the token.
    const before = new Set(traceReportNames(traceDir));
    await session.sendText("/trace");
    const report = await waitForNewTraceReport(traceDir, before);
    const refusedCalls = [
      ...report.all("network_call"),
      ...report.problems("network_call").map((problem) => problem.call as { status?: number }),
    ].filter((call) => call.status === 401) as Array<{ gateway_error?: string }>;
    expect(refusedCalls.length).toBeGreaterThan(1);
    for (const call of refusedCalls) {
      expect(String(call.gateway_error)).toContain("GATEWAY_REFUSED_FOR_TEST");
    }
    expect(report.text).not.toContain(LOGIN_TOKEN);
    expect(report.text).not.toContain(ACQUIRED_LOGIN_TOKEN);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a sign-in code that expires while a request waits retries once with the current login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-code-expired-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const unauthorized = () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    });
    gateway = startFakeGateway([unauthorized, unauthorized, fakeGatewayFinalText("EXPIRED_CODE_RECOVERY_RESPONSE")]);
    // The refresh is rejected, so fx opens sign-in, and the code expires
    // before anyone approves it.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      expireDeviceCode: true,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after the code expires.");
    await session.waitForText("Press Enter to retry with your current login", TIMEOUT);
    // fx tried the current login once by itself, and that refusal did not
    // open a second sign-in.
    await session.waitForPane(
      (pane) => gateway!.requests.length === 2 && pane.includes("Sign-in expired · waiting"),
      TIMEOUT,
    );
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(1);
    const expired = await session.captureFullScrollback();
    expect(expired).not.toContain("run /login to try again");

    await session.sendKeys("Enter");
    await session.waitForText("EXPIRED_CODE_RECOVERY_RESPONSE", TIMEOUT);
    expect(gateway.requests).toHaveLength(3);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a gateway error on the resend after a sign-in code expires keeps the sign-in wait",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-poll-503-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const unauthorized = () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    });
    const unavailable = () => new Response(JSON.stringify({ error: { message: "try later" } }), {
      status: 503,
      headers: { "content-type": "application/json" },
    });
    gateway = startFakeGateway([unauthorized, unavailable, fakeGatewayFinalText("POLL_503_RECOVERY_RESPONSE")]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      expireDeviceCode: true,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after the gateway recovers.");
    await session.waitForText("Press Enter to retry with your current login", TIMEOUT);
    await session.waitForPane((pane) => gateway!.requests.length === 2, TIMEOUT);
    // A retry after the 503 would come within a few seconds. The request
    // keeps waiting for the sign-in instead, and opens no second one.
    await Bun.sleep(5_000);
    expect(gateway.requests).toHaveLength(2);
    const pane = await session.capturePane();
    expect(pane).toContain("Sign-in expired · waiting");
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(1);

    await session.sendKeys("Enter");
    await session.waitForText("POLL_503_RECOVERY_RESPONSE", TIMEOUT);
    expect(gateway.requests).toHaveLength(3);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a sign-in code that expires during an earlier request's resend does not resend a resumed request that waits for a sign-in",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-closed-early-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    const unauthorized = () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    });
    const WAITING_PROMPT = "Answer once I sign in.";
    const EARLIER_PROMPT = "Answer after the codes expire.";
    let approved = false;
    const oauthOptions = {
      rejectRefreshGrant: true,
      expireDeviceCode: false,
      approveDeviceCode: () => approved,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    };
    let releaseResend: () => void = () => {};
    const resendReleased = new Promise<void>((resolve) => (releaseResend = resolve));
    let earlierSends = 0;
    gateway = startDynamicFakeGateway(async (body) => {
      const sent = gateway!.requests.at(-1)?.headers.get("authorization");
      if (body.includes(EARLIER_PROMPT)) {
        earlierSends += 1;
        if (earlierSends === 1) return unauthorized();
        // The resend after the first code expires is still on the wire when
        // the second code expires, and then the gateway takes the login.
        await resendReleased;
        return fakeGatewayFinalText("EARLIER_REQUEST_ANSWER");
      }
      if (body.includes(WAITING_PROMPT) && sent === `Bearer ${ACQUIRED_LOGIN_TOKEN}`) {
        return fakeGatewayFinalText("RESUMED_AFTER_SIGN_IN");
      }
      return unauthorized();
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, oauthOptions);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    const env = { AI_GATEWAY_API_KEY: undefined };
    const sendsOf = (prompt: string) => gateway!.requests.filter((request) => request.body.includes(prompt));

    // A request waits for a sign-in when fx dies.
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, env);
    await session.waitForComposer(TIMEOUT);
    await session.sendText(WAITING_PROMPT);
    await session.waitForPane((pane) => pane.includes("Sign-in expired · waiting") && pane.includes("TEST-CODE"), TIMEOUT);
    process.kill(session.processPid(), "SIGKILL");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    await session.kill();
    expect(sendsOf(WAITING_PROMPT)).toHaveLength(1);

    // The refused refresh removed the login; the user signs in again
    // elsewhere. In a new fx, another request's sign-in code expires, and so
    // does the code of a /login while the resend that followed is still on
    // the wire.
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    oauthOptions.expireDeviceCode = true;
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      ...env,
      FX_TRACE_SCOPES: "auth,recovery",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText(EARLIER_PROMPT);
    await session.waitForText("Press Enter to retry with your current login", TIMEOUT);
    await session.waitForPane(() => earlierSends === 2, TIMEOUT);
    // While the turn runs, the provider picker takes keys but shows no rows.
    // Enter picks its first row, vercel, once its list is ready, and is
    // ignored until then.
    await session.sendText("/login");
    const pickerDeadline = Date.now() + TIMEOUT;
    for (;;) {
      await session.sendKeys("Enter");
      const moved = await session.waitForPane((pane) => pane.includes("┃ /login vercel"), 1_000).then(() => true, () => false);
      if (moved) break;
      if (Date.now() > pickerDeadline) throw new Error("the provider picker never took Enter");
    }
    // Its first method, a browser sign-in, starts a sign-in whose code expires.
    await session.sendKeys("Enter");
    const expiriesWhileWaiting = () => existsSync(tracePath)
      ? (readFileSync(tracePath, "utf8").match(/sign-in code expired; the waiting request tries its saved login/g) ?? []).length
      : 0;
    await session.waitForPane(() => expiriesWhileWaiting() === 2, TIMEOUT);
    releaseResend();
    await session.waitForText("EARLIER_REQUEST_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // The request that waited for a sign-in, resumed in this fx, still waits
    // for one. Once the sign-in fx opened for it has asked for its token, an
    // early resend would long be on its way.
    oauthOptions.expireDeviceCode = false;
    const before = sendsOf(WAITING_PROMPT).length;
    const tokenPolls = () => oauth!.requests.filter((request) => request.grantType === "urn:ietf:params:oauth:grant-type:device_code").length;
    const pollsBefore = tokenPolls();
    await session.sendText("/resume");
    await session.waitForPane((pane) => pane.includes("Sessions") && pane.includes("[Current workspace]"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("Sign-in expired · waiting") && pane.includes("TEST-CODE"), TIMEOUT);
    await session.waitForPane(() => tokenPolls() > pollsBefore, TIMEOUT);
    expect(sendsOf(WAITING_PROMPT)).toHaveLength(before);
    approved = true;
    await session.waitForText("› Vercel Labs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("RESUMED_AFTER_SIGN_IN", TIMEOUT);
    const transcript = await session.captureFullScrollback();
    expect(transcript.slice(transcript.lastIndexOf("session resumed"))).not.toContain("API access denied");
    expect(readFileSync(tracePath, "utf8")).toMatch(/event=answer_dropped .*event=sign_in_closed origin=start/);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

/** A gateway that refuses the seeded login, as it does once another fx process
 * replaced it, and answers a request sent with a new sign-in. */
function startSharedLoginGateway(answer: string) {
  const respond = () => {
    const sent = gateway!.requests.at(-1)?.headers.get("authorization");
    if (sent === `Bearer ${ACQUIRED_LOGIN_TOKEN}`) return fakeGatewayFinalText(answer);
    return new Response(JSON.stringify({ error: { message: "token expired" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    });
  };
  return startFakeGateway(Array.from({ length: 20 }, () => respond));
}

tmuxTest(
  "a sign-in finished in one session continues another session waiting for it",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-shared-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const otherStderrPath = join(home, "other-stderr.log");
    writeFileSync(otherStderrPath, "");
    gateway = startSharedLoginGateway("SHARED_SIGN_IN_RESPONSE");
    const approved = new Set<string>();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
      approveDeviceCode: (code) => approved.has(code),
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    const other = await startFx(home, otherStderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await other.waitForComposer(TIMEOUT);
      // Both sessions' requests are refused and the login's refresh is
      // refused, so each session waits and opens its own sign-in.
      const signingIn = (pane: string) => pane.includes("Sign-in expired · waiting") && pane.includes("Sign in with Vercel");
      await session.sendText("Answer in the first session.");
      await session.waitForPane(signingIn, TIMEOUT);
      await other.sendText("Answer in the second session.");
      await other.waitForPane(signingIn, TIMEOUT);

      // The user approves only the first session's code.
      approved.add("device-code-1");
      await session.waitForText("› Vercel Labs", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("SHARED_SIGN_IN_RESPONSE", TIMEOUT);

      // The second session takes that login within seconds, not at its next
      // try minutes later, and closes its own sign-in.
      const continued = await other.waitForPane((pane) => pane.includes("SHARED_SIGN_IN_RESPONSE"), 10_000);
      expect(continued).not.toContain("Sign in with Vercel");
      expect(await other.captureFullScrollback()).toContain("Signed in from another fx session. Continuing with that login.");
      const otherRequests = gateway.requests.filter((request) => request.body.includes("Answer in the second session."));
      expect(otherRequests.at(-1)?.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(otherStderrPath, "utf8")).toBe("");
    } finally {
      await other.kill();
    }
  },
  90_000,
);

tmuxTest(
  "a team picked during a sign-in wait sends the waiting request with that team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-team-change-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    // The first answer says the login expired. After that, AI Gateway
    // refuses the first team and takes the login for the second.
    gateway = startDynamicFakeGateway(() => {
      const requests = gateway!.requests;
      const team = requests[requests.length - 1]?.headers.get("x-vercel-ai-gateway-team");
      if (requests.length > 1 && team === "team_456") return fakeGatewayFinalText("TEAM_CHANGE_RESPONSE");
      return new Response(JSON.stringify({ error: { message: requests.length === 1 ? "token expired" : "not allowed for this team" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      });
    });
    // The refresh token is rejected, so fx opens a sign-in, and its team
    // choice comes while the request waits.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer on the team I pick.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await session.waitForText("› Vercel Labs", TIMEOUT);
    // The sign-in saved its login before the team choice. While the choice
    // takes its time, the request waits for it and is not sent on the old
    // team with that login.
    const waitingRequests = gateway.requests.length;
    await Bun.sleep(2_500);
    expect(gateway.requests).toHaveLength(waitingRequests);
    await session.sendLiteral("other");
    await session.waitForText("› Other Team", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Other Team (other-team).", TIMEOUT);
    await session.waitForText("TEAM_CHANGE_RESPONSE", TIMEOUT);
    // The waiting request was sent again only with the team just picked.
    expect(gateway.requests.map((request) => request.headers.get("x-vercel-ai-gateway-team"))).toEqual(["team_123", "team_456"]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "a refused login names the team fx sent and how to choose another",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-refused-team-notice-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startDynamicFakeGateway(() => new Response(JSON.stringify({ error: { message: "not allowed for this team" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    }));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer with the team fx has.");
    await session.waitForPane((pane) => pane.includes("Gateway refused the login"), TIMEOUT);
    const refused = await session.captureFullScrollback();
    expect(refused).toContain("not allowed for this team");
    expect(refused).toContain("Vercel team example-internal-team");
    expect(refused).toContain("Wrong team? Press Esc twice, run /login, choose another team, and send it again");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a refused login whose saved team slug has control characters names the team id and keeps fx running",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-refused-team-bad-slug-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startDynamicFakeGateway(() => new Response(JSON.stringify({ error: { message: "not allowed for this team" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    }));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    // fx does not check a saved login's team slug when it loads it.
    const authPath = join(home, ".fx", "auth.json");
    const auth = JSON.parse(readFileSync(authPath, "utf8"));
    auth.team_slug = "\u001b]2;SLUG_TITLE\u0007\u001b[2J\u202eSLUG_TEXT";
    writeFileSync(authPath, JSON.stringify(auth) + "\n", { mode: 0o600 });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer with the team fx has.");
    await session.waitForPane((pane) => pane.includes("Gateway refused the login"), TIMEOUT);
    await session.waitForText("for the Vercel team team_123.", TIMEOUT);
    const refused = await session.captureFullScrollback();
    expect(refused).not.toContain("SLUG_TITLE");
    expect(refused).not.toContain("SLUG_TEXT");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "Esc while a refused login waits ends the request",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-refused-login-esc-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const refused = () => new Response(JSON.stringify({ error: { message: "refused for test" } }), {
      status: 401,
      headers: { "content-type": "application/json" },
    });
    gateway = startFakeGateway(Array.from({ length: 20 }, () => refused));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Stop while the gateway refuses my login.");
    await session.waitForPane((pane) => pane.includes("Gateway refused the login"), TIMEOUT);
    // Esc twice within a second interrupts a turn, as during any recovery
    // wait. Both presses go out without a screen capture between them, so a
    // slow capture on a loaded machine cannot push the second past that
    // second.
    await session.sendKeys("Escape");
    await Bun.sleep(200);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("Gateway refused the login"), TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const sent = gateway.requests.length;
    // Longer than the wait the request was in, so a resend would have come.
    await Bun.sleep(3_000);
    expect(gateway.requests).toHaveLength(sent);
    // The gateway's reason shows once, not again when the turn ends.
    const ended = await session.captureFullScrollback();
    expect(ended.split("refused for test").length - 1).toBe(1);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a sign-in code that expires with no request waiting keeps the /login hint",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-code-expired-idle-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { expireDeviceCode: true });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("The Vercel sign-in code expired", TIMEOUT);
    const transcript = await session.captureFullScrollback();
    // The notice wraps at the pane's width.
    expect(transcript.replace(/\s+/g, " ")).toContain("The current credential is unchanged; run /login to try again.");
    expect(transcript).not.toContain("Press Enter to retry with your current login");
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// A new fx login replaces a saved one only after AI Gateway serves its team
// (`tests/tla/team_readiness/TeamPick.tla` RefusedTeamNeverReplacesLogin).
// `fx login vercel` checks first; the TUI never starts a new sign-in while a
// working login is saved, as these two tests show, and its team sign-in
// checks first (`login_flow.completeTeamSignIn`).
tmuxTest(
  "/login with a working fx login opens its team list and starts no sign-in that could replace it",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-keeps-working-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    // The login is in the login store, so every file that holds it can be
    // compared byte for byte, with no old record for the first read to move.
    writeKeyedSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    const before = fxLoginStoreSnapshot(home);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => /vercel-labs · current/.test(pane), TIMEOUT);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(0);
    expect(fxLoginStoreSnapshot(home)).toEqual(before);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a sign-in that a request opens after the issuer refused the refresh has no saved login left to replace",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-recovery-no-saved-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
    ]);
    // The person never approves the code, so the sign-in stays open.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      approveDeviceCode: () => false,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in again.");
    await session.waitForText("Sign in with Vercel", TIMEOUT);
    // The first read moved the old record into the login store, and the
    // refused refresh removed it there: no login is left, in either place.
    expect(anyFxLoginStored(home)).toBe(false);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "signing in again on the team a login saved by its slug says it kept the team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-recovery-sign-in-slug-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
      fakeGatewayFinalText("SLUG_TEAM_RECOVERY_RESPONSE"),
    ]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    // The saved login names its team by slug.
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "vercel-labs");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in on the same team.");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await session.waitForText("› Vercel Labs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("SLUG_TEAM_RECOVERY_RESPONSE", TIMEOUT);
    const signedIn = await session.captureFullScrollback();
    expect(signedIn).toContain("Using Vercel team Vercel Labs (vercel-labs).");
    expect(signedIn).not.toContain("Changed Vercel team");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a prompt sent during a running turn queues at once while its fx login refresh is due",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-queued-refresh-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const firstTurn = heldFakeGatewayFinalText();
    gateway = startFakeGateway([
      () => firstTurn.response,
      fakeGatewayFinalText("QUEUED_PROMPT_RESPONSE"),
    ]);
    // A refresh on the input loop would freeze the terminal this long.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      tokenDelayMs: 5_000,
    });
    // fx refreshes an fx login one minute before it expires, so this token
    // serves the first turn and falls due while that turn still runs.
    const refreshDueAt = Date.now() + 8_000;
    writeSeededFxLogin(home, refreshDueAt + 60_000, oauth.issuerUrl, "team_123");

    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
        AI_GATEWAY_API_KEY: undefined,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Start the long answer.");
      while (gateway.requests.length < 1) {
        if (Date.now() >= refreshDueAt) throw new Error("the first turn did not start before the refresh came due");
        await Bun.sleep(25);
      }
      await session.waitForPane((pane) => pane.includes("Working"), TIMEOUT);
      await Bun.sleep(Math.max(0, refreshDueAt - Date.now()) + 250);

      const queued = "QUEUED_WHILE_REFRESH_DUE";
      await session.sendText(queued);
      const responsiveDraft = "TERMINAL_RESPONSIVE_WHILE_QUEUING";
      await session.sendLiteral(responsiveDraft);
      await session.waitForPane((pane) => pane.includes(responsiveDraft), 1_000);
      // Nothing refreshed on the way in; the worker refreshes when the turn starts.
      expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(0);
      await session.sendKeys("C-u");
      await session.sendKeys("C-k");

      firstTurn.release("FIRST_TURN_RESPONSE");
      await session.waitForText("QUEUED_PROMPT_RESPONSE", TIMEOUT);
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain(queued);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      firstTurn.dispose();
    }
  },
  60_000,
);

// The same recovery on the two subscriptions: their sign-in is a browser
// flow, which the test completes the way the browser would.
for (const provider of ["codex", "grok"] as const) {
  const label = provider === "codex" ? "Codex" : "Grok";
  tmuxTest(
    `an expired ${label} sign-in during a request opens its sign-in and finishes the request`,
    async () => {
      home = mkdtempSync(join(tmpdir(), `fx-tui-recovery-${provider}-sign-in-`));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      gateway = startFakeGateway([]);
      // The first request is refused and so is the refresh, so only a new
      // sign-in can help.
      chatgptOauth = startFakeChatGptOAuth({ unauthorizedResponses: provider === "codex" ? 1 : 0, rejectRefresh: true });
      const grok = startFakeGrokOAuth({ unauthorizedResponses: provider === "grok" ? 1 : 0, rejectRefresh: true });
      try {
        // A token the fake did not issue, for the same account.
        const stale = provider === "codex"
          ? chatgptAccessToken().replace("signature", "stale-signature")
          : "grok-stale-access-token";
        if (provider === "codex") writeSeededChatGptLogin(home, stale);
        else writeSeededGrokLogin(home, stale);
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
          provider, models: { codex: "gpt-5.6-sol", grok: "grok-4.6" },
        }), { mode: 0o600 });

        session = await startFx(home, stderrPath, gateway, undefined, undefined, {
          ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined,
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText(`Answer after I sign in to ${label} again.`);
        // fx opens the subscription's own sign-in while the request waits.
        const waiting = await session.waitForPane(
          (pane) => pane.includes(`Authorize with ${label}`),
          TIMEOUT,
        );
        expect(waiting).toContain("Sign-in expired · waiting");
        await completeDisplayedSubscriptionLogin(
          session,
          `Authorize with ${label}`,
          provider === "codex" ? `${chatgptOauth.baseUrl}/oauth/authorize?` : `${grok.baseUrl}/oauth2/authorize?`,
        );
        await session.waitForText(provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE", TIMEOUT);

        const sent = provider === "codex"
          ? chatgptOauth.requests.filter((request) => request.path === "/chatgpt/responses")
          : grok.requests.filter((request) => request.path === "/v1/responses");
        expect(sent).toHaveLength(2);
        expect(sent[0]!.authorization).toBe(`Bearer ${stale}`);
        expect(sent[1]!.authorization).toBe(`Bearer ${provider === "codex" ? chatgptOauth.accessToken : grok.initialAccessToken}`);
        expect(sent[1]!.body).toContain(`Answer after I sign in to ${label} again.`);
        // Nothing went to the Gateway.
        expect(gateway.requests).toHaveLength(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        grok.stop();
      }
    },
    60_000,
  );
}

tmuxTest(
  "one Esc during the sign-in fx opened closes it and ends the request",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-recovery-sign-in-esc-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
      fakeGatewayFinalText("MUST_NOT_RUN"),
    ]);
    // The device code stays unapproved, so the sign-in screen stays up.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      tokenDelayMs: 20_000,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Stop while I would sign in.");
    await session.waitForPane(
      (pane) => pane.includes("Sign in with Vercel") && pane.includes("TEST-CODE") &&
        pane.includes("Sign-in expired · waiting"),
      TIMEOUT,
    );
    await session.sendKeys("Escape");
    await session.waitForPane(
      (pane) => !pane.includes("Sign in with Vercel") && !pane.includes("Sign-in expired"),
      TIMEOUT,
    );
    await session.waitForComposer(TIMEOUT);

    expect(gateway.requests).toHaveLength(1);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "the sign-in fx opens during a request closes the /status panel over it, and Esc goes to the sign-in",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-recovery-sign-in-status-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    // The 401 waits until /status is open, so the sign-in opens under it.
    const requested = Promise.withResolvers<void>();
    const refuse = Promise.withResolvers<void>();
    gateway = startFakeGateway([
      async () => {
        requested.resolve();
        await refuse.promise;
        return new Response(JSON.stringify({ error: { message: "token expired" } }), {
          status: 401,
          headers: { "content-type": "application/json" },
        });
      },
      fakeGatewayFinalText("MUST_NOT_RUN"),
    ]);
    // The device code stays unapproved, so the sign-in screen stays up.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      tokenDelayMs: 20_000,
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
        AI_GATEWAY_API_KEY: undefined,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Ask me to sign in while /status is open.");
      await requested.promise;
      await session.sendText("/status");
      await waitForStatusPanel(session, TIMEOUT);
      refuse.resolve();

      await session.waitForPane(
        (pane) => pane.includes("Sign in with Vercel") && pane.includes("TEST-CODE") &&
          pane.includes("Sign-in expired · waiting") && !showsStatusPanel(pane.split("\n")),
        TIMEOUT,
      );
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => !pane.includes("Sign in with Vercel") && !pane.includes("Sign-in expired"),
        TIMEOUT,
      );
      await session.waitForComposer(TIMEOUT);
      expect(showsStatusPanel((await session.capturePane()).split("\n"))).toBe(false);

      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      refuse.resolve();
    }
  },
  60_000,
);

tmuxTest(
  "Esc while a Vercel sign-in prepares stops its request and saves nothing",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-sign-in-preparing-esc-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // Issuer discovery stays slow enough to see the preparing state.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, 1, { discoveryDelayMs: 5_000 });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    const preparing = await session.waitForPane(
      (pane) => pane.includes("Sign in with Vercel") && pane.includes("Preparing sign-in"),
      2_000,
    );
    expect(preparing).not.toContain("Authorize with Vercel");

    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("Preparing sign-in"), 1_000);
    // Past the discovery delay, a sign-in that kept going would have asked
    // for a device code.
    await Bun.sleep(5_500);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(0);
    expect(anyFxLoginStored(home)).toBe(false);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "inline sign-in renders the device flow and Ctrl+C cancels without a session",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-inline-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, 1, {
      tokenDelayMs: 5_000,
    });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    const signInScreen = await session.waitForPane(
      (pane) =>
        pane.includes("Sign in with Vercel") &&
        pane.includes("TEST-CODE") &&
        pane.includes("Authorize with Vercel") &&
        pane.includes("Waiting for authorization") &&
        pane.includes("enter reopens browser · esc cancels"),
      TIMEOUT,
    );
    expect(signInScreen).not.toContain("Starting Vercel sign-in");
    // The device page is a link, not its address printed out.
    expect(signInScreen).toMatch(/^   Open\s+Authorize with Vercel$/m);
    expect(signInScreen).not.toContain("/verify");

    await session.sendKeys("C-c");
    await session.waitForComposer(TIMEOUT);

    expect(session.isAlive()).toBe(true);
    expect(anyFxLoginStored(home)).toBe(false);
    expect(await session.captureFullScrollback()).not.toContain("Signed in to Vercel.");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "Codex sign-in renders browser OAuth without a device code and cancels cleanly",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-chatgpt-cancel-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth();

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      chatgptOauth.env,
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Down");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    const signInScreen = await session.waitForPane(
      (pane) =>
        pane.includes("Sign in with Codex") &&
        pane.includes("Authorize with Codex") &&
        pane.includes("Waiting for authorization") &&
        pane.includes("enter reopens browser · esc cancels"),
      TIMEOUT,
    );
    expect(signInScreen).toMatch(/^Sign in with Codex\s+Waiting for authorization…$/m);
    expect(signInScreen).toMatch(/^  Open\s+Authorize with Codex$/m);
    expect(signInScreen).toMatch(/^enter reopens browser · esc cancels$/m);
    expect(signInScreen).not.toContain("Code   ");
    expect(signInScreen).not.toContain(`${chatgptOauth.baseUrl}/oauth/authorize?`);
    const signInEscapes = await session.capturePaneEscapes();
    expect(signInEscapes).toContain(`\x1b]8;id=fx-codex-auth;${chatgptOauth.baseUrl}/oauth/authorize?`);
    expect(signInEscapes).toContain("\x1b]8;;\x1b\\");
    await session.sendKeys("C-c");
    await session.waitForComposer(TIMEOUT);

    expect(session.isAlive()).toBe(true);
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
    expect(await session.captureFullScrollback()).not.toContain("Signed in with Codex.");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

for (const [provider, previousProvider] of [
  ["codex", "gateway"],
  ["grok", "gateway"],
  ["gateway", "codex"],
  ["gateway", "grok"],
] as const) {
  for (const resumeMode of ["startup", "picker"] as const) {
    tmuxTest(
      `${provider} ${resumeMode} resume authenticates the model catalog before the first prompt from ${previousProvider}`,
      async () => {
        home = mkdtempSync(join(tmpdir(), "fx-auth-resume-"));
        stderrPath = join(home, "stderr.log");
        gateway = startFakeGateway(provider === "gateway" ? [
          fakeGatewayFinalText("GATEWAY_RESUME_SEED"),
          fakeGatewayFinalText("GATEWAY_RESUME_REPLY"),
        ] : []);
        oauth = startFakeOAuth(null);
        chatgptOauth = startFakeChatGptOAuth();
        const grok = startFakeGrokOAuth();
        try {
          writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
          writeSeededChatGptLogin(home, chatgptOauth.accessToken);
          writeSeededGrokLogin(home, grok.initialAccessToken);
          const models = { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol", grok: "grok-4.20" };
          const model = models[provider];
          const otherModel = provider === "codex" ? "gpt-5.4-mini" : provider === "grok" ? "grok-4.6" : model;
          const settingsPath = join(home, ".fx", "settings.json");
          writeFileSync(settingsPath, JSON.stringify({ provider, credential_source: "fx_login", models }) + "\n", { mode: 0o600 });
          const env = {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_MODEL: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
            ...chatgptOauth.env,
            ...grok.env,
          };
          const seeded = await runFx(["ask", "--json", "--auto", "Save the provider resume fixture."], {
            env,
            timeoutMs: TIMEOUT,
          });
          expect(seeded.code, `stdout: ${seeded.stdout}\nstderr: ${seeded.stderr}`).toBe(0);
          const saved = JSON.parse(seeded.stdout) as { session_id: string; output: string };
          expect(saved.session_id).toMatch(/^[a-zA-Z0-9_-]+$/);
          expect(saved.output).toContain(provider === "gateway" ? "GATEWAY_RESUME_SEED" : provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE");
          const preferences = { provider: previousProvider, credential_source: "fx_login", models };
          writeFileSync(settingsPath, JSON.stringify(preferences) + "\n", { mode: 0o600 });
          chatgptOauth.requests.length = 0;
          grok.requests.length = 0;
          gateway.requests.length = 0;
          gateway.modelRequests.length = 0;

          session = await startFx(
            home,
            stderrPath,
            gateway,
            oauth.issuerUrl,
            undefined,
            env,
            undefined,
            resumeMode === "startup" ? saved.session_id : undefined,
          );
          await session.waitForComposer(TIMEOUT);
          if (resumeMode === "picker") {
            await session.sendText("/resume");
            await session.waitForPane((pane) => pane.includes("Sessions") && /\bturns?\b/.test(pane), TIMEOUT);
            await session.sendKeys("Enter");
            await session.waitForText("» session resumed:", TIMEOUT);
          }
          await session.sendText("/model");
          const catalog = await session.waitForPane(
            (pane) => /^Models\s/m.test(pane) && pane.includes(model) && pane.includes(otherModel),
            10_000,
          );
          if (provider !== "gateway") expect(catalog).not.toContain(FAKE_GATEWAY_MODEL);
          const direct = provider === "codex" ? chatgptOauth : grok;
          const catalogPath = provider === "codex" ? "/chatgpt/models" : "/v1/models";
          const responsePath = provider === "codex" ? "/chatgpt/responses" : "/v1/responses";
          const token = provider === "gateway" ? LOGIN_TOKEN : provider === "codex" ? chatgptOauth.accessToken : grok.initialAccessToken;
          const catalogAuthorizations = provider === "gateway"
            ? gateway.modelRequests.map((request) => request.headers.get("authorization"))
            : direct.requests.filter((request) => request.path === catalogPath).map((request) => request.authorization);
          const responses = () => provider === "gateway"
            ? gateway!.requests.map((request) => ({ authorization: request.headers.get("authorization"), body: request.body }))
            : direct.requests.filter((request) => request.path === responsePath);
          expect(catalogAuthorizations.length).toBeGreaterThan(0);
          const catalogSources = catalogAuthorizations.map((authorization) =>
            authorization === `Bearer ${LOGIN_TOKEN}` ? "fx_login"
              : authorization === `Bearer ${chatgptOauth!.accessToken}` ? "codex"
                : authorization === `Bearer ${grok.initialAccessToken}` ? "grok"
                  : authorization === null ? "public" : "other");
          expect(catalogSources).toEqual(Array(catalogSources.length).fill(provider === "gateway" ? "fx_login" : provider));
          expect(gateway.requests).toHaveLength(0);
          expect(chatgptOauth.requests.filter((request) => request.path === "/chatgpt/responses")).toHaveLength(0);
          expect(grok.requests.filter((request) => request.path === "/v1/responses")).toHaveLength(0);
          expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toEqual(preferences);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes("esc close"), TIMEOUT);
          await session.sendKeys("C-u");
          await session.waitForComposer(TIMEOUT);
          await session.sendText("Continue the restored provider session.");
          await session.waitForPane(() => responses().length > 0, 10_000);
          expect(responses()).toHaveLength(1);
          expect(responses()[0]!.authorization).toBe(`Bearer ${token}`);
          expect(responses()[0]!.body).toContain("Continue the restored provider session.");
          if (provider === "gateway") await session.waitForText("GATEWAY_RESUME_REPLY", TIMEOUT);
          if (provider !== "gateway") expect(gateway.requests).toHaveLength(0);
          if (provider !== "codex") expect(chatgptOauth.requests.filter((request) => request.path === "/chatgpt/responses")).toHaveLength(0);
          if (provider !== "grok") expect(grok.requests.filter((request) => request.path === "/v1/responses")).toHaveLength(0);
          for (const [authorizations, expected] of [
            [[...gateway.requests, ...gateway.modelRequests].map((request) => request.headers.get("authorization")), LOGIN_TOKEN],
            [chatgptOauth.requests.map((request) => request.authorization), chatgptOauth.accessToken],
            [grok.requests.map((request) => request.authorization), grok.initialAccessToken],
          ] as const) {
            for (const authorization of authorizations) {
              if (authorization !== null) expect(authorization).toBe(`Bearer ${expected}`);
            }
          }
          expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toEqual(preferences);
          const scrollback = await session.captureFullScrollback();
          expect(scrollback).not.toContain(token);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          await session.sendText("/quit");
          await session.waitForSessionEnd();
        } finally {
          grok.stop();
        }
      },
      60_000,
    );
  }
}

tmuxTest(
  "provider switch before the first prompt discards the previous credential prewarm",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-prewarm-provider-switch-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(null);
    chatgptOauth = startFakeChatGptOAuth();
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ credential_source: "fx_login" }) + "\n",
      { mode: 0o600 },
    );

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      ...chatgptOauth.env,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await waitForTrace(tracePath, "prompt credential prewarm start outcome=started");
    await openProviderPicker(session);
    await session.sendKeys("Down");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Switched to Codex subscription", TIMEOUT);

    await session.sendText("Use the selected subscription for the first prompt.");
    await session.waitForText("CHATGPT_DIRECT_RESPONSE", 10_000);
    const responses = chatgptOauth.requests.filter(
      (request) => request.path === "/chatgpt/responses",
    );
    expect(responses).toHaveLength(1);
    expect(responses[0]!.authorization).toBe(`Bearer ${chatgptOauth.accessToken}`);
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "provider switch reauthenticates current Codex and replaces an unavailable model",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-chatgpt-success-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models() {
        return [{ id: "openai/gpt-5.6-sol", type: "language", tags: ["tool-use"] }];
      },
    });
    chatgptOauth = startFakeChatGptOAuth();

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      {
        ...chatgptOauth.env,
        FX_MODEL: undefined,
      },
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/model openai/gpt-5.6-sol");
    await session.waitForText("Switched to openai/gpt-5.6-sol", TIMEOUT);
    await openProviderPicker(session);
    await session.sendKeys("Down");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Sign in with Codex", TIMEOUT);
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForText("Switched to Codex subscription with gpt-5.6-sol.", TIMEOUT);

    const authPath = join(home, ".fx", "chatgpt-auth.json");
    expect(existsSync(authPath)).toBe(true);
    expect(statSync(authPath).mode & 0o077).toBe(0);

    await readStatusPanel(session, TIMEOUT, (panel) => panel.fields.Provider === "Codex subscription");
    await session.sendLiteralText("/model");
    await session.sendKeys("Tab");
    const picker = await session.waitForPane(
      (pane) =>
        pane.includes("gpt-5.6-sol") &&
        pane.includes("gpt-5.4-mini"),
      TIMEOUT,
    );
    const pickerRows = picker.split("\n").filter((line) => /^\s+gpt-/.test(line));
    expect(pickerRows.join("\n")).not.toContain("openai/gpt-5.6-sol");
    await session.sendKeys("Escape");
    await session.sendKeys("C-c");
    await session.waitForComposer(TIMEOUT);
    await session.sendLiteralText("/model gpt-5.6-sol");
    await session.sendKeys("Space");
    await session.sendLiteralText("max");
    await session.sendKeys("Space");
    await session.sendLiteralText("fast");
    await session.sendKeys("Enter");
    await session.waitForText("Switched to gpt-5.6-sol", TIMEOUT);
    await session.sendText("/fast");
    await session.waitForText("fast: off", TIMEOUT);
    await session.sendText("/fast");
    await session.waitForText("fast: on", TIMEOUT);
    await session.sendText("Use the Codex subscription directly.");
    await session.waitForText("CHATGPT_DIRECT_RESPONSE", TIMEOUT);
    const directRequest = chatgptOauth.requests.find(
      (request) => request.path === "/chatgpt/responses",
    );
    expect(directRequest?.authorization).toBe(`Bearer ${chatgptOauth.accessToken}`);
    const directBody = JSON.parse(directRequest?.body ?? "{}") as {
      model?: string;
      service_tier?: string;
      max_output_tokens?: number;
      reasoning?: { effort?: string };
    };
    expect(directBody.model).toBe("gpt-5.6-sol");
    expect(directBody.service_tier).toBe("priority");
    expect(directBody.max_output_tokens).toBeUndefined();
    expect(directBody.reasoning?.effort).toBe("max");
    for (const request of [...gateway.requests, ...gateway.modelRequests]) {
      expect(request.headers.get("authorization")).not.toBe(
        `Bearer ${chatgptOauth.accessToken}`,
      );
    }
    await session.sendText("/model");
    const codexCatalog = await session.waitForPane(
      (pane) =>
        /^Models\s/m.test(pane) &&
        pane.includes("gpt-5.6-sol") &&
        pane.includes("gpt-5.4-mini") &&
        !pane
          .split("\n")
          .filter((line) => /^\s+\S*gpt-/.test(line))
          .some((line) => line.includes("openai/gpt-5.6-sol")),
      TIMEOUT,
    );
    expect(codexCatalog).toContain("< All >");
    for (const vendor of ["Anthropic", "OpenAI", "xAI", "Z.AI", "Others"]) {
      expect(codexCatalog).not.toContain(vendor);
    }
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("esc close"), TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const authorizeRequestsBeforeRoundTrip = chatgptOauth.requests.filter(
      (request) => request.path === "/oauth/authorize",
    ).length;
    const settingsPath = join(home, ".fx", "settings.json");
    const gatewayModelBefore = JSON.parse(readFileSync(settingsPath, "utf8")).models.gateway;
    expect(typeof gatewayModelBefore).toBe("string");
    const savedCodex = JSON.parse(readFileSync(settingsPath, "utf8"));
    expect(savedCodex.models.gateway).toBe(gatewayModelBefore);
    expect(savedCodex.models.codex).toBe("gpt-5.6-sol");
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    session = null;

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      {
        ...chatgptOauth.env,
        FX_MODEL: undefined,
      },
    );
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panel.fields.Model === "gpt-5.6-sol");
    await selectEnvKeyCredential(session);
    await session.waitForText("Switched to Vercel AI Gateway", TIMEOUT);
    const savedGateway = JSON.parse(readFileSync(settingsPath, "utf8"));
    expect(savedGateway.provider).toBe("gateway");
    expect(savedGateway.models.gateway).toBe(gatewayModelBefore);
    expect(savedGateway.models.codex).toBe("gpt-5.6-sol");
    await openProviderPicker(session);
    await session.sendKeys("Down");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Switched to Codex subscription", TIMEOUT);
    const restoredCodex = JSON.parse(readFileSync(settingsPath, "utf8"));
    expect(restoredCodex.provider).toBe("codex");
    expect(restoredCodex.models.gateway).toBe(gatewayModelBefore);
    expect(restoredCodex.models.codex).toBe("gpt-5.6-sol");
    expect(chatgptOauth.requests.filter((request) => request.path === "/oauth/authorize"))
      .toHaveLength(authorizeRequestsBeforeRoundTrip);
    const gatewaySwitches = await scrollbackCount(session, "Switched to Vercel AI Gateway");
    await session.sendText("/logout codex");
    await session.waitForText("Signed out of Codex.", TIMEOUT);
    expect(existsSync(authPath)).toBe(false);
    // The fallback to the Gateway loads its catalog after the sign-out notice,
    // and the Status panel shows the provider of the moment it opened.
    await waitForNewScrollbackText(session, "Switched to Vercel AI Gateway", gatewaySwitches);
    await readStatusPanel(session, TIMEOUT, (panel) => panel.fields.Model === gatewayModelBefore);
    expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("gateway");
    chatgptOauth.setModels([
      { slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 128000 },
      { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
    ]);
    await openProviderPicker(session);
    await session.sendKeys("Down");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Sign in with Codex", TIMEOUT);
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForText("Switched to Codex subscription with gpt-5.4-mini.", TIMEOUT);
    const reauthenticated = JSON.parse(readFileSync(settingsPath, "utf8"));
    expect(reauthenticated.provider).toBe("codex");
    expect(reauthenticated.models.codex).toBe("gpt-5.4-mini");
    expect(chatgptOauth.requests.filter((request) => request.path === "/oauth/authorize"))
      .toHaveLength(authorizeRequestsBeforeRoundTrip + 1);
    await session.sendKeys("C-c");

    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "interactive Codex login activates a Codex catalog model",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-chatgpt-login-activation-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth();

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      { ...chatgptOauth.env, FX_MODEL: undefined },
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Down");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForText("Switched to Codex subscription with gpt-5.6-sol.", TIMEOUT);

    const selected = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
    expect(selected.provider).toBe("codex");
    expect(selected.models.codex).toBe("gpt-5.6-sol");
    await readStatusPanel(session, TIMEOUT, (panel) => panel.fields.Provider === "Codex subscription");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "ChatGPT response transport cancels blocked HTTP without stopping the shell",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-chatgpt-response-cancel-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth({ responseDelayMs: 10_000 });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
      { mode: 0o600 },
    );

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      {
        ...chatgptOauth.env,
        FX_MODEL: undefined,
      },
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Cancel the blocked Codex response.");
    await session.waitForPane(
      () => chatgptOauth!.requests.some((request) => request.path === "/chatgpt/responses"),
      TIMEOUT,
    );
    const cancelStarted = Date.now();
    await session.sendKeys("C-c");
    const cancelledPane = await session.waitForAllText(
      ["What can fx do differently?", "▪ Cancelled"],
      TIMEOUT,
    );
    await session.waitForComposer(TIMEOUT);
    expect(Date.now() - cancelStarted).toBeLessThan(500);
    expect(cancelledPane).toContain("▪ Cancelled");
    expect(cancelledPane).not.toContain("⊘ Cancelled");
    expect(cancelledPane).not.toContain("Cancelling");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a rejected Codex refresh retires the session without using Gateway credentials",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-chatgpt-rejected-refresh-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth({ rejectRefresh: true });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken, Date.now() - 60_000);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
      { mode: 0o600 },
    );

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      { ...chatgptOauth.env, FX_MODEL: undefined },
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("retire the rejected Codex login");
    await session.waitForPane(
      (pane) =>
        pane.includes("Codex subscription sign-in expired.") &&
        pane.includes("press enter to sign in again."),
      TIMEOUT,
    );

    const refreshRequests = chatgptOauth.requests.filter(
      (request) => request.path === "/chatgpt/token" && request.body?.includes('"grant_type":"refresh_token"'),
    );
    expect(refreshRequests).toHaveLength(1);
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a Codex sign-in that opens over Ctrl+P gives the draft back, and the next key is kept",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-signin-over-ctrl-p-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => {
      refreshArrived = resolve;
    });
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth({
      rejectRefresh: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
    });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken, Date.now() - 60_000);
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
      ...chatgptOauth.env,
      FX_TRACE_SCOPES: "input,auth",
    });
    await session.waitForComposer(TIMEOUT);

    // The switch's refresh waits, so its sign-in opens later, on its own.
    await session.sendText("/provider codex");
    await arrived;
    await session.sendLiteral("keep my draft");
    await session.waitForText("keep my draft", TIMEOUT);
    await session.sendKeys("C-p");
    await session.waitForPane((pane) => !pane.includes("keep my draft") && /^Models\s/m.test(pane), TIMEOUT);
    await session.sendLiteral("gpt");
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ gpt"), TIMEOUT);
    releaseRefresh();
    await waitForTrace(tracePath, "menu closed and its query cleared reason=auth_picker_opened menu=model query_bytes=3");

    // The sign-in ends with no key pressed in fx.
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForPane((pane) => !pane.includes("Authorize with Codex") && pane.includes("keep my draft"), TIMEOUT);
    await session.sendLiteral("x");
    await session.waitForText("keep my draftx", TIMEOUT);
    expect(readFileSync(tracePath, "utf8")).not.toContain("discarding borrowed composer");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// A request's sign-in opens over help, which it leaves open
// (`composer_menu.own_draft_menus`), and the footer draws the team list on
// top. The arrows, Enter, and Esc go to the team list, and help is still
// there after.
for (const key of ["Enter", "Escape"] as const) {
  tmuxTest(
    `${key === "Enter" ? "Down and Enter" : "Esc"} on a sign-in that opens over help go to the team list the footer draws`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-signin-over-help-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const tracePath = join(home, "trace.log");
      let refreshArrived!: () => void;
      const arrived = new Promise<void>((resolve) => {
        refreshArrived = resolve;
      });
      let releaseRefresh!: () => void;
      const released = new Promise<void>((resolve) => {
        releaseRefresh = resolve;
      });
      gateway = startFakeGateway([
        () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
          status: 401,
          headers: { "content-type": "application/json" },
        }),
        fakeGatewayFinalText("SIGN_IN_OVER_HELP_RESPONSE"),
      ]);
      // The refresh waits, so the sign-in opens later, on its own, and is
      // then rejected.
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
        rejectRefreshGrant: true,
        beforeRefreshResponse: async () => {
          refreshArrived();
          await released;
        },
        teams: [
          { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
          { id: "team_456", slug: "other-team", name: "Other Team" },
        ],
      });
      writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
        AI_GATEWAY_API_KEY: undefined,
        FX_TRACE_SCOPES: "input,auth",
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Answer after I sign in again.");
      await arrived;
      await session.sendText("/help");
      await session.waitForText("Commands ", TIMEOUT);
      releaseRefresh();
      const picker = await session.waitForPane(
        (pane) => pane.includes("Vercel team · Search:") && pane.includes("› Vercel Labs"),
        TIMEOUT,
      );
      expect(picker).not.toContain("Commands ");

      if (key === "Enter") {
        await session.sendKeys("Down");
        await session.waitForText("› Other Team", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("SIGN_IN_OVER_HELP_RESPONSE", TIMEOUT);
        expect(await session.captureFullScrollback()).toContain("Changed Vercel team to Other Team (other-team).");
      } else {
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("Vercel team · Search:"), TIMEOUT);
      }
      await session.waitForText("Commands ", TIMEOUT);
      expect(readFileSync(tracePath, "utf8")).not.toContain("reason=escape menu=help");
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

// Ctrl+C on that sign-in steps it back one stage and goes no further: it arms
// no exit and stops no turn, not even the request that waits for the sign-in,
// and the search help holds in the composer under it stays (RULES D9).
tmuxTest(
  "Ctrl+C on a sign-in that opens over help steps it back, stops no turn, and keeps help's search",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-signin-over-help-ctrl-c-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => {
      refreshArrived = resolve;
    });
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    gateway = startFakeGateway([
      () => new Response(JSON.stringify({ error: { message: "token expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
    ]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "input,auth,shutdown",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer after I sign in again.");
    await arrived;
    await session.sendText("/help");
    await session.waitForText("Commands ", TIMEOUT);
    await session.sendLiteral("mod");
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ mod"), TIMEOUT);
    releaseRefresh();
    await session.waitForText("Vercel team · Search:", TIMEOUT);

    // Ctrl+C goes back to the picker's setup step, the next one closes it,
    // and help is there with its search.
    await session.sendKeys("C-c");
    const setup = await session.waitForPane(
      (text) => !text.includes("Vercel team · Search:") && text.includes("Credential source"),
      TIMEOUT,
    );
    expect(setup).not.toContain("press ctrl+c again to exit");
    expect(setup.split("\n").some((line) => line.trim() === "┃ mod")).toBe(true);
    await session.sendKeys("C-c");
    const help = await session.waitForPane(
      (text) => !text.includes("Credential source") && text.includes("/model"),
      TIMEOUT,
    );
    expect(help).not.toContain("press ctrl+c again to exit");
    expect(help.split("\n").some((line) => line.trim() === "┃ mod")).toBe(true);
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("draft cleared reason=ctrl_c");
    expect(trace).not.toContain("ctrl_c_exit_hint_armed");
    expect(trace).not.toContain("cancel active operation");
    expect(trace).not.toContain("reason=ctrl_c_pending_submission");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const OWN_WAIT_DONE = "OWN_WAIT_MAIN_DONE";

// Main's request is refused for its token, the refresh is refused too, and
// the sign-in fx opens for that request ends on the team list while the
// request waits for it. Every later request gets the final reply. Returns the
// trace path.
async function openSignInForWaitingRequest(tmpPrefix: string): Promise<string> {
  home = mkdtempSync(join(tmpdir(), tmpPrefix));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  let refreshArrived!: () => void;
  const arrived = new Promise<void>((resolve) => {
    refreshArrived = resolve;
  });
  let releaseRefresh!: () => void;
  const released = new Promise<void>((resolve) => {
    releaseRefresh = resolve;
  });
  let refused = false;
  gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
    if (!refused) {
      refused = true;
      return Response.json({ error: { message: "token expired" } }, { status: 401 });
    }
    return fakeGatewayFinalText(OWN_WAIT_DONE);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
    rejectRefreshGrant: true,
    beforeRefreshResponse: async () => {
      refreshArrived();
      await released;
    },
    teams: [
      { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" },
      { id: "team_beta", slug: "beta-team", name: "Beta Team" },
    ],
  });
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_alpha");
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
    AI_GATEWAY_API_KEY: undefined,
    FX_TRACE_SCOPES: "input,auth,recovery",
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("OWN_WAIT_MAIN_TASK");
  await arrived;
  releaseRefresh();
  await session.waitForPane((pane) => pane.includes("Vercel team · Search:") && pane.includes("Sign-in expired"), TIMEOUT);
  return tracePath;
}

/** Ctrl+C on the team list goes back to the picker's setup step and stops
 * nothing: the request still waits, and no exit is armed. */
async function stepBackFromTeamList(tracePath: string): Promise<void> {
  await session!.sendKeys("C-c");
  const setup = await session!.waitForPane(
    (pane) => (!pane.includes("Vercel team · Search:") && pane.includes("Credential source")) || pane.includes("Cancelled"),
    TIMEOUT,
  );
  expect(setup).not.toContain("Cancelled");
  expect(setup).toContain("Sign-in expired");
  expect(setup).not.toContain("press ctrl+c again to exit");
  expect(readFileSync(tracePath, "utf8")).not.toContain("cancel active operation");
}

// Ctrl+C on the sign-in never stops the request that waits for it, though one
// Esc there ends it. The request goes on once the sign-in finishes.
tmuxTest(
  "Ctrl+C never stops a request that waits for its own sign-in: picking the team again sends it",
  async () => {
    const tracePath = await openSignInForWaitingRequest("fx-tui-own-wait-ctrl-c-team-");
    await stepBackFromTeamList(tracePath);

    await session!.waitForText("› Vercel team", TIMEOUT);
    await session!.sendKeys("Enter");
    await session!.waitForText("Vercel team · Search:", TIMEOUT);
    await session!.sendKeys("Enter");
    await session!.waitForText(OWN_WAIT_DONE, TIMEOUT);
    expect(gateway!.requestCount()).toBe(2);
    expect(readFileSync(tracePath, "utf8")).not.toContain("cancel active operation");
    expect(session!.isAlive()).toBe(true);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

// The request waits on after Ctrl+C closes the sign-in, as the status row
// says, and Enter on the empty composer sends it with the login the sign-in
// saved.
tmuxTest(
  "Ctrl+C never stops a request that waits for its own sign-in: closing the sign-in leaves it waiting, and Enter sends it",
  async () => {
    const tracePath = await openSignInForWaitingRequest("fx-tui-own-wait-ctrl-c-enter-");
    await stepBackFromTeamList(tracePath);

    await session!.sendKeys("C-c");
    const closed = await session!.waitForPane(
      (pane) => (!pane.includes("Credential source") && !pane.includes("Vercel team · Search:")) || pane.includes("Cancelled"),
      TIMEOUT,
    );
    expect(closed).not.toContain("Cancelled");
    expect(closed).toContain("Sign-in expired");
    expect(closed).not.toContain("press ctrl+c again to exit");

    await session!.sendKeys("Enter");
    await session!.waitForText(OWN_WAIT_DONE, TIMEOUT);
    expect(gateway!.requestCount()).toBe(2);
    expect(readFileSync(tracePath, "utf8")).not.toContain("cancel active operation");
    expect(session!.isAlive()).toBe(true);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

// Opens the agent list with the search "main", over which a sign-in opens
// on its own: main's next request is refused for its token, and the token
// refresh is held until the list is open. Returns the trace path.
async function openSignInOverAgentList(tmpPrefix: string, traceScopes: string): Promise<string> {
  home = mkdtempSync(join(tmpdir(), tmpPrefix));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  let refreshArrived!: () => void;
  const arrived = new Promise<void>((resolve) => {
    refreshArrived = resolve;
  });
  let releaseRefresh!: () => void;
  const released = new Promise<void>((resolve) => {
    releaseRefresh = resolve;
  });
  // Main hands a task to a subagent, so the agent list has a second row.
  // The next prompt's request is refused for its token.
  gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
    if (body.includes("AGENTS_SIGN_IN_TRIGGER")) {
      return Response.json({ error: { message: "token expired" } }, { status: 401 });
    }
    if (!body.includes("AGENTS_MAIN_TASK")) {
      return fakeGatewaySse([
        { type: "text-delta", id: "child_done", delta: "AGENTS_CHILD_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    if (!body.includes('"main_call_1"')) {
      return fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "main_call_1",
          toolName: "subagent",
          input: { request: { action: "message", agent: "helper", message: "AGENTS_CHILD_TASK" } },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "main_done", delta: "AGENTS_MAIN_DONE" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
    rejectRefreshGrant: true,
    beforeRefreshResponse: async () => {
      refreshArrived();
      await released;
    },
    teams: [
      { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
      { id: "team_456", slug: "other-team", name: "Other Team" },
    ],
  });
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
    AI_GATEWAY_API_KEY: undefined,
    FX_TRACE_SCOPES: traceScopes,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("AGENTS_MAIN_TASK");
  await session.waitForText("AGENTS_MAIN_DONE", TIMEOUT);

  await session.sendText("AGENTS_SIGN_IN_TRIGGER");
  await arrived;
  await session.sendKeys("C-x");
  await session.waitForText("esc back", TIMEOUT);
  await session.sendLiteral("main");
  await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ main"), TIMEOUT);
  releaseRefresh();
  await session.waitForText("Vercel team · Search:", TIMEOUT);
  return tracePath;
}

// Shift+Enter on that sign-in over the agent list does what it does over
// help: a newline would break the list's search, so it changes nothing.
tmuxTest(
  "Shift+Enter on a sign-in that opens over the agent list keeps the picker and the list's search",
  async () => {
    const tracePath = await openSignInOverAgentList("fx-tui-signin-over-agents-shift-enter-", "input,auth,shutdown");
    const toHex = (seq: string) => Array.from(Buffer.from(seq), (b) => b.toString(16).padStart(2, "0"));
    await session.sendHexBytes(toHex("\x1b[13;2u"));
    await waitForTrace(tracePath, "insert_newline ignored reason=agents_menu_active");
    const pane = await session.capturePane();
    expect(pane).toContain("Vercel team · Search:");
    const composerLines = pane.split("\n").filter((line) => line.startsWith("┃"));
    expect(composerLines.at(-1)?.trim()).toBe("┃ main");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// `/fork`'s question shows over a sign-in that opens under it, so a control
// key the question drops, such as Ctrl+U, closes no sign-in behind it, and
// neither does a click on the composer row, in a terminal that still sends
// mouse reports.
tmuxTest(
  "Ctrl+U and a click on /fork's question keep the sign-in that opened under it",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-signin-under-fork-question-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => {
      refreshArrived = resolve;
    });
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    let releaseChild!: () => void;
    const childReleased = new Promise<void>((resolve) => {
      releaseChild = resolve;
    });
    // Main hands a task to a subagent, whose reply waits for the test, and
    // the subagent's report opens a turn of main's that is refused for its
    // token.
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (body.includes("FORK_SIGN_IN_CHILD_DONE")) {
        return Response.json({ error: { message: "token expired" } }, { status: 401 });
      }
      if (!body.includes("FORK_SIGN_IN_MAIN_TASK")) {
        await childReleased;
        return fakeGatewaySse([
          { type: "text-delta", id: "child_done", delta: "FORK_SIGN_IN_CHILD_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }
      if (body.includes("FORK_SIGN_IN_SECOND")) {
        return fakeGatewaySse([
          { type: "text-delta", id: "second_done", delta: "FORK_SIGN_IN_SECOND_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }
      if (!body.includes('"main_call_1"')) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "helper", message: "FORK_SIGN_IN_CHILD_TASK" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: "main_done", delta: "FORK_SIGN_IN_MAIN_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "input,auth,shutdown",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("FORK_SIGN_IN_MAIN_TASK");
    await session.waitForText("FORK_SIGN_IN_MAIN_DONE", TIMEOUT);
    await session.sendText("FORK_SIGN_IN_SECOND");
    await session.waitForText("FORK_SIGN_IN_SECOND_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/fork");
    await session.waitForText("enter fork", TIMEOUT);
    // Up from the row below the newest prompt to that prompt (D119).
    await session.sendKeys("Up");
    await session.sendKeys("Enter");
    await session.waitForText("Bring 1 subagent into the fork?", TIMEOUT);

    releaseChild();
    await arrived;
    releaseRefresh();
    // The notice comes in the step that opens the team picker, which the
    // question covers.
    const covered = await session.waitForText("Choose a team to finish setup", TIMEOUT);
    expect(covered).toContain("Bring 1 subagent into the fork?");
    expect(covered).not.toContain("Vercel team · Search:");

    await session.sendKeys("C-u");
    await waitForTrace(tracePath, "fork question ignored shortcut reason=not_an_answer");
    // A primary press and release on the composer row, its first row from
    // the top being row 1.
    const composerRow = (await session.capturePaneGrid()).findLastIndex((line) => line.startsWith("┃")) + 1;
    expect(composerRow).toBeGreaterThan(0);
    const toHex = (seq: string) => Array.from(Buffer.from(seq), (b) => b.toString(16).padStart(2, "0"));
    await session.sendHexBytes(toHex(`\x1b[<0;3;${composerRow}M\x1b[<0;3;${composerRow}m`));
    await session.sendKeys("n");
    const forked = await session.waitForPane(
      (pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"),
      TIMEOUT,
    );
    expect(forked).toContain("› Vercel Labs");
    expect(readFileSync(tracePath, "utf8")).toContain("composer press ignored reason=prompt_shows");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

async function waitUntil(holds: () => boolean, what: string): Promise<void> {
  const started = Date.now();
  while (!holds()) {
    if (Date.now() - started >= TIMEOUT) throw new Error(`Timed out waiting for ${what}`);
    await Bun.sleep(25);
  }
}

/** The gateway's completion requests that carry `marker`, not a title's. */
function completionRequestsWith(marker: string) {
  return gateway!.requests.filter((request) => request.body.includes(marker) && !request.body.includes(TITLE_GENERATION_MARKER));
}

/** The original session's id, from the fork's notice. */
function forkSourceId(pane: string): string {
  const id = /fx --resume (\S+)/.exec(pane)?.[1];
  if (id === undefined) throw new Error(`no fork notice in pane:\n${pane}`);
  return id;
}

/**
 * Main hands a task to a subagent, and the subagent's report opens a turn of
 * main's. The gateway refuses that turn's first request for its token, the
 * refresh is refused too, and the turn waits for a sign-in, whose team
 * picker opens under `/fork`'s question. Any later request of that turn
 * gets FORK_SIGN_IN_RETRIED_DONE.
 */
async function openForkQuestionOverSignInWait(
  prefix: string,
  options: {
    env?: Record<string, string>;
    permissionMode?: "ask";
    /** The sign-in's device code waits for approval instead of being
     * approved at once; the helper sets `expire`, which makes the code
     * expire at its next poll. */
    heldDeviceCode?: { expire?: () => void };
  } = {},
): Promise<string> {
  home = mkdtempSync(join(tmpdir(), prefix));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  let refreshArrived!: () => void;
  const arrived = new Promise<void>((resolve) => {
    refreshArrived = resolve;
  });
  let releaseRefresh!: () => void;
  const released = new Promise<void>((resolve) => {
    releaseRefresh = resolve;
  });
  let releaseChild!: () => void;
  const childReleased = new Promise<void>((resolve) => {
    releaseChild = resolve;
  });
  let reportRequests = 0;
  gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
    if (body.includes("FORK_TOOL_PROMPT")) {
      if (body.includes('"fork_tool_1"')) {
        return fakeGatewaySse([
          { type: "text-delta", id: "fork_tool_done", delta: "FORK_TOOL_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }
      return fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "fork_tool_1",
          toolName: "shell",
          input: { request: { action: "run", command: "touch fork-must-not-exist" } },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    if (body.includes("FORK_SIGN_IN_CHILD_DONE")) {
      reportRequests += 1;
      if (reportRequests === 1) return Response.json({ error: { message: "token expired" } }, { status: 401 });
      return fakeGatewaySse([
        { type: "text-delta", id: "retried", delta: "FORK_SIGN_IN_RETRIED_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    if (!body.includes("FORK_SIGN_IN_MAIN_TASK")) {
      await childReleased;
      return fakeGatewaySse([
        { type: "text-delta", id: "child_done", delta: "FORK_SIGN_IN_CHILD_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    if (body.includes("FORK_SIGN_IN_SECOND")) {
      return fakeGatewaySse([
        { type: "text-delta", id: "second_done", delta: "FORK_SIGN_IN_SECOND_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    if (!body.includes('"main_call_1"')) {
      return fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "main_call_1",
          toolName: "subagent",
          input: { request: { action: "message", agent: "helper", message: "FORK_SIGN_IN_CHILD_TASK" } },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "main_done", delta: "FORK_SIGN_IN_MAIN_DONE" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
  const oauthOptions: NonNullable<Parameters<typeof startFakeOAuth>[4]> = {
    rejectRefreshGrant: true,
    beforeRefreshResponse: async () => {
      refreshArrived();
      await released;
    },
    teams: [
      { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
      { id: "team_456", slug: "other-team", name: "Other Team" },
    ],
  };
  if (options.heldDeviceCode) {
    oauthOptions.approveDeviceCode = () => false;
    options.heldDeviceCode.expire = () => {
      oauthOptions.expireDeviceCode = true;
    };
  }
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, oauthOptions);
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
    AI_GATEWAY_API_KEY: undefined,
    FX_TRACE_SCOPES: "input,auth,host,recovery",
    ...options.env,
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("FORK_SIGN_IN_MAIN_TASK");
  await session.waitForText("FORK_SIGN_IN_MAIN_DONE", TIMEOUT);
  await session.sendText("FORK_SIGN_IN_SECOND");
  await session.waitForText("FORK_SIGN_IN_SECOND_DONE", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
  if (options.permissionMode) {
    await session.sendText(`/permissions ${options.permissionMode}`);
    await session.waitForText(`${options.permissionMode} · gpt-5`, TIMEOUT);
  }
  await session.sendText("/fork");
  await session.waitForText("enter fork", TIMEOUT);
  // Up from the row below the newest prompt to that prompt (D119).
  await session.sendKeys("Up");
  await session.sendKeys("Enter");
  await session.waitForText("Bring 1 subagent into the fork?", TIMEOUT);
  releaseChild();
  await arrived;
  releaseRefresh();
  if (options.heldDeviceCode) {
    const devicePolls = () => oauth!.requests.filter((request) => request.grantType === "urn:ietf:params:oauth:grant-type:device_code").length;
    await waitUntil(() => devicePolls() > 0, "the sign-in's first device code poll");
    expect(await session.capturePane()).toContain("Bring 1 subagent into the fork?");
  } else {
    const covered = await session.waitForText("Choose a team to finish setup", TIMEOUT);
    expect(covered).toContain("Bring 1 subagent into the fork?");
  }
  await waitForTrace(tracePath, "request waits for sign-in source=fx_login");
  expect(completionRequestsWith("FORK_SIGN_IN_CHILD_DONE")).toHaveLength(1);
  return tracePath;
}

// The maintainer's rule: a turn that waits for a sign-in stays with its own
// session. `/fork` then opens the fork in another instance, and the sign-in,
// which is the profile's, sends the turn again in the original session while
// the fork is on screen.
tmuxTest(
  "a sign-in completed after /fork sends the turn that waited for it again in its own session, not the fork",
  async () => {
    const tracePath = await openForkQuestionOverSignInWait("fx-tui-fork-over-sign-in-wait-");
    await session.sendKeys("n");
    const forked = await session.waitForPane(
      (pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"),
      TIMEOUT,
    );
    const originalId = forkSourceId(forked);
    await waitForTrace(tracePath, "instance_launched");
    expect(completionRequestsWith("FORK_SIGN_IN_CHILD_DONE")).toHaveLength(1);

    await session.sendKeys("Enter");
    await session.waitForText("Using Vercel team Vercel Labs", TIMEOUT);
    await waitForTrace(tracePath, "signed in; continuing the waiting request");
    await waitUntil(() => completionRequestsWith("FORK_SIGN_IN_CHILD_DONE").length >= 2, "the waiting turn's second request");
    const sent = completionRequestsWith("FORK_SIGN_IN_CHILD_DONE");
    expect(sent).toHaveLength(2);
    expect(sent[1]!.headers.get("x-session-id")).toBe(originalId);
    await waitUntil(() => savedText(home!, originalId).includes("FORK_SIGN_IN_RETRIED_DONE"), "the original session's saved reply");

    // The fork is on screen as the second instance, and its history holds
    // neither the waiting turn nor its reply.
    const pane = await session.waitForPane((text) => text.includes("fx 2/2"), TIMEOUT);
    expect(pane).toContain("session forked");
    expect(pane).not.toContain("FORK_SIGN_IN_RETRIED_DONE");
    const forkIds = rootSessionIds(home!).filter((id) => id !== originalId);
    expect(forkIds).toHaveLength(1);
    const forkText = savedText(home!, forkIds[0]!);
    expect(forkText).not.toContain("FORK_SIGN_IN_CHILD_DONE");
    expect(forkText).not.toContain("FORK_SIGN_IN_RETRIED_DONE");
    expect(gateway!.requests.filter((request) => request.headers.get("x-session-id") === forkIds[0])).toHaveLength(0);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// The fork's instance runs in the mode its source runs in, as an in-place
// fork does, never the launch's: a launch in auto or full access whose
// source the person set to ask forks into ask.
for (const launch of [
  { name: "auto", env: {} as Record<string, string>, footer: "auto · gpt-5" },
  { name: "full access", env: { FX_PERMISSION_MODE: "full-access" }, footer: "full access · gpt-5" },
]) {
  tmuxTest(
    `a fork that /fork opens beside a turn waiting for a sign-in keeps its source's ask mode when the launch runs in ${launch.name}`,
    async () => {
      await openForkQuestionOverSignInWait("fx-tui-fork-over-sign-in-mode-", { env: launch.env, permissionMode: "ask" });
      await session.sendKeys("n");
      await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("Using Vercel team Vercel Labs", TIMEOUT);
      await waitUntil(() => completionRequestsWith("FORK_SIGN_IN_CHILD_DONE").length >= 2, "the waiting turn's second request");

      const forkPane = await session.waitForPane((pane) => pane.includes("fx 2/2") && pane.includes("ask · gpt-5"), TIMEOUT);
      expect(forkPane).not.toContain(launch.footer);
      // The fork's composer holds its restored prompt; a tool call in the fork
      // asks first.
      await session.sendKeys("C-u");
      await session.sendText("FORK_TOOL_PROMPT");
      const approval = await session.waitForText("Would you like to run the following command?", TIMEOUT);
      expect(approval).toContain("touch fork-must-not-exist");
      expect(completionRequestsWith("FORK_TOOL_DONE")).toHaveLength(0);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

// The sign-in is the profile's: two instances whose requests wait for the
// same sign-in both go on once it completes, each in its own session.
tmuxTest(
  "a completed sign-in continues two instances that wait for it, each once in its own session",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-two-sign-in-waits-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    const seen = new Map<string, number>();
    const arrivals: Record<string, () => void> = {};
    const arrived = Object.fromEntries(
      ["TWO_WAIT_FIRST", "TWO_WAIT_SECOND"].map((marker) => [marker, new Promise<void>((resolve) => (arrivals[marker] = resolve))]),
    );
    let releaseBoth!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseBoth = resolve;
    });
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      for (const marker of ["TWO_WAIT_FIRST", "TWO_WAIT_SECOND"]) {
        if (!body.includes(marker)) continue;
        const count = (seen.get(marker) ?? 0) + 1;
        seen.set(marker, count);
        if (count === 1) {
          arrivals[marker]!();
          await released;
          return Response.json({ error: { message: "token expired" } }, { status: 401 });
        }
        return fakeGatewaySse([
          { type: "text-delta", id: marker, delta: `${marker}_DONE` },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: "other", delta: "OTHER_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "input,auth,host,recovery",
    });
    await session.waitForComposer(TIMEOUT);
    // Each instance's request is refused once both are in flight, the first
    // instance's while the second is on screen, so both wait for the same
    // sign-in.
    await session.sendText("TWO_WAIT_FIRST");
    await arrived.TWO_WAIT_FIRST;
    await session.sendText("/launch");
    await session.waitForText("fx 2/2", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("TWO_WAIT_SECOND");
    await arrived.TWO_WAIT_SECOND;
    releaseBoth();
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("TWO_WAIT_SECOND_DONE", TIMEOUT);
    await waitUntil(() => completionRequestsWith("TWO_WAIT_FIRST").length >= 2, "the first instance's second request");
    const first = completionRequestsWith("TWO_WAIT_FIRST");
    const second = completionRequestsWith("TWO_WAIT_SECOND");
    expect(first).toHaveLength(2);
    expect(first[1]!.headers.get("x-session-id")).toBe(first[0]!.headers.get("x-session-id"));
    expect(second).toHaveLength(2);
    const secondSession = second.at(-1)!.headers.get("x-session-id");
    expect(secondSession).not.toBe(first[1]!.headers.get("x-session-id"));
    expect(second.every((request) => request.headers.get("x-session-id") === secondSession)).toBe(true);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// Two instances whose first requests the gateway holds until the test lets
// each be refused, for the sign-in their requests then wait for. `approve`
// approves the sign-in's device code; until then it waits for the person.
async function startTwoInstancesHeldForSignIn(prefix: string) {
  home = mkdtempSync(join(tmpdir(), prefix));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  const markers = ["HELD_FIRST", "HELD_SECOND"] as const;
  const seen = new Map<string, number>();
  const arrivals: Record<string, () => void> = {};
  const releases: Record<string, () => void> = {};
  const arrived = Object.fromEntries(markers.map((marker) => [marker, new Promise<void>((resolve) => (arrivals[marker] = resolve))]));
  const released = Object.fromEntries(markers.map((marker) => [marker, new Promise<void>((resolve) => (releases[marker] = resolve))]));
  gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
    for (const marker of markers) {
      if (!body.includes(marker)) continue;
      const count = (seen.get(marker) ?? 0) + 1;
      seen.set(marker, count);
      if (count === 1) {
        arrivals[marker]!();
        await released[marker];
        return Response.json({ error: { message: "token expired" } }, { status: 401 });
      }
      return fakeGatewaySse([
        { type: "text-delta", id: marker, delta: `${marker}_DONE` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "other", delta: "OTHER_DONE" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
  let approved = false;
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
    rejectRefreshGrant: true,
    approveDeviceCode: () => approved,
    teams: [
      { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
      { id: "team_456", slug: "other-team", name: "Other Team" },
    ],
  });
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
    AI_GATEWAY_API_KEY: undefined,
    FX_TRACE_SCOPES: "input,auth,host,recovery",
  });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("HELD_FIRST");
  await arrived.HELD_FIRST;
  await session.sendText("/launch");
  await session.waitForText("fx 2/2", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
  const deviceCodesIssued = () => oauth!.requests.filter((request) => request.path === "/oauth/device").length;
  return {
    arrived,
    release: (marker: (typeof markers)[number]) => releases[marker]!(),
    approve: () => {
      approved = true;
    },
    deviceCodesIssued,
  };
}

// One sign-in serves every request that waits for it (`continueSignInWaiters`
// in `app_auth_runtime.zig`). A hidden instance's request that starts waiting
// while the sign-in on screen still waits for its code starts no second one,
// which would drop that code, or replace the team list once the sign-in
// reached it.
tmuxTest(
  "a hidden instance that starts waiting for the sign-in already open on screen starts no second one, and that sign-in continues both",
  async () => {
    const held = await startTwoInstancesHeldForSignIn("fx-tui-hidden-wait-open-sign-in-");
    await session.sendText("HELD_SECOND");
    await held.arrived.HELD_SECOND;
    held.release("HELD_SECOND");
    await session.waitForText("TEST-CODE", TIMEOUT);
    expect(held.deviceCodesIssued()).toBe(1);

    held.release("HELD_FIRST");
    const waiting = await session.waitForPane((pane) => pane.includes("fx 1 needs you"), TIMEOUT);
    expect(waiting).toContain("TEST-CODE");
    expect(held.deviceCodesIssued()).toBe(1);

    held.approve();
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("HELD_SECOND_DONE", TIMEOUT);
    await waitUntil(() => completionRequestsWith("HELD_FIRST").length >= 2, "the first instance's second request");
    const first = completionRequestsWith("HELD_FIRST");
    const second = completionRequestsWith("HELD_SECOND");
    expect(first).toHaveLength(2);
    expect(second).toHaveLength(2);
    expect(first[1]!.headers.get("x-session-id")).toBe(first[0]!.headers.get("x-session-id"));
    expect(second[1]!.headers.get("x-session-id")).toBe(second[0]!.headers.get("x-session-id"));
    expect(second[1]!.headers.get("x-session-id")).not.toBe(first[1]!.headers.get("x-session-id"));
    expect(held.deviceCodesIssued()).toBe(1);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// With no sign-in open, a hidden instance's request that starts waiting opens
// one on the screen of the instance on show, and the team chosen there
// continues it.
tmuxTest(
  "a hidden instance that starts waiting for a sign-in opens it over the idle instance on screen, and the team chosen there continues it",
  async () => {
    const held = await startTwoInstancesHeldForSignIn("fx-tui-hidden-wait-idle-screen-");
    held.approve();
    held.release("HELD_FIRST");
    const picker = await session.waitForPane((pane) => pane.includes("Vercel team · Search:") && pane.includes("fx 1 needs you"), TIMEOUT);
    expect(picker).toContain("fx 2/2");
    expect(held.deviceCodesIssued()).toBe(1);
    await session.sendKeys("Enter");
    await waitUntil(() => completionRequestsWith("HELD_FIRST").length >= 2, "the first instance's second request");
    const first = completionRequestsWith("HELD_FIRST");
    expect(first).toHaveLength(2);
    expect(first[1]!.headers.get("x-session-id")).toBe(first[0]!.headers.get("x-session-id"));
    expect(held.deviceCodesIssued()).toBe(1);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "Esc on the sign-in that a turn left waiting under /fork sends nothing",
  async () => {
    const tracePath = await openForkQuestionOverSignInWait("fx-tui-fork-over-sign-in-esc-");
    await session.sendKeys("n");
    await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"), TIMEOUT);
    await waitForTrace(tracePath, "instance_launched");

    await session.sendKeys("Escape");
    const closed = await session.waitForPane((pane) => !pane.includes("Vercel team · Search:") && pane.includes("fx 2/2"), TIMEOUT);
    expect(closed).toContain("session forked");
    expect(readFileSync(tracePath, "utf8")).not.toContain("signed in; continuing the waiting request");
    expect(completionRequestsWith("FORK_SIGN_IN_CHILD_DONE")).toHaveLength(1);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// A turn of the original session waits, hidden, for
// a Vercel sign-in. The fork on screen signs out of its fx login, which leaves
// no selection, and another fx session then saves another Vercel account's
// login before its team is chosen. That login names no team, and nothing ties
// it to the hidden turn, so the turn never sends it with its own team. A new
// fx files it in the login store under the key of no team, which the hidden
// turn's key is not; an old fx saves its one-login record, which the hidden
// turn reads in place, refuses as another key's, and leaves to the old fx.
for (const saver of ["new", "old"] as const) {
  tmuxTest(
    saver === "new"
      ? "a hidden turn waiting for a Vercel sign-in never sends another account's login that names no team, after the fork on screen signed out"
      : "a hidden turn waiting for a Vercel sign-in never sends another account's login that names no team that an old fx saved, after the fork on screen signed out",
    async () => {
      const tracePath = await openForkQuestionOverSignInWait("fx-tui-fork-teamless-login-", {
        env: { FX_TRACE_SCOPES: "input,auth,host,recovery,gateway" },
      });
      await session.sendKeys("n");
      await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"), TIMEOUT);
      await waitForTrace(tracePath, "instance_launched");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Vercel team · Search:") && pane.includes("fx 2/2"), TIMEOUT);
      await session.sendKeys("C-u");
      await session.sendText("/logout vercel");
      await session.waitForText("Signed out of fx.", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      // Another fx session signs in to another Vercel account and saves the
      // login before the person chooses a team there.
      const otherToken = "other-account-teamless-token";
      const otherLogin = {
        issuer: oauth!.issuerUrl,
        client_id: "test-client",
        access_token: otherToken,
        refresh_token: "other-account-refresh-token",
        expires_at_ms: Date.now() + 60 * 60 * 1000,
        scope: "openid",
        token_type: "Bearer",
      };
      const traceBeforeSave = readFileSync(tracePath, "utf8").length;
      if (saver === "new") {
        expect(signInKeyedFxLogin(home!, otherLogin)).toBe("_");
      } else {
        const authPath = join(home!, ".fx", "auth.json");
        writeFileSync(authPath, JSON.stringify({ version: 1, ...otherLogin }) + "\n", { mode: 0o600 });
        chmodSync(authPath, 0o600);
      }

      // The hidden turn's watch reads its own key's login about once a
      // second. It finds nothing new there, refuses the other login, or sends
      // it; two reads that find nothing new, after the save, end the wait too.
      const traceSinceSave = () => readFileSync(tracePath, "utf8").slice(traceBeforeSave);
      const sentOtherToken = () =>
        gateway!.requests
          .filter((request) => request.headers.get("authorization") === `Bearer ${otherToken}`)
          .map((request) => ({ team: request.headers.get("x-vercel-ai-gateway-team"), waitedTurn: request.body.includes("FORK_SIGN_IN_CHILD_DONE") }));
      const refused = /event=credential_refresh_failed .*source=fx_login mode=stored err=CredentialAuthorityChanged/;
      const notTaken = /stored login not taken source=fx_login reason=nothing_new_for_key key_bytes=[1-9]/g;
      const checked = () => refused.test(traceSinceSave()) || (traceSinceSave().match(notTaken)?.length ?? 0) >= 2;
      await waitUntil(() => checked() || sentOtherToken().length > 0, "the hidden turn's check of the saved login");
      expect(sentOtherToken()).toEqual([]);
      expect(checked()).toBe(true);
      if (saver === "old") {
        expect(oldFxRecord(home!)?.access_token).toBe(otherToken);
        expect(storedKeyedFxLogin(home!)).toBeNull();
      } else {
        expect(storedKeyedFxLogin(home!)?.access_token).toBe(otherToken);
      }
      expect(traceSinceSave()).not.toContain("signed in; continuing the waiting request");
      expect(completionRequestsWith("FORK_SIGN_IN_CHILD_DONE")).toHaveLength(1);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

/** Opens the agent list, checks that it shows both instances, and closes it. */
async function expectBothInstancesListed(): Promise<void> {
  await session!.sendKeys("C-x");
  const list = await session!.waitForText("enter switch", TIMEOUT);
  expect(list).toContain("fx 1");
  expect(list).toContain("fx 2");
  await session!.sendKeys("Escape");
  await session!.waitForPane((pane) => !pane.includes("enter switch"), TIMEOUT);
}

// The sign-in that a turn left waiting under `/fork` expires while the fork
// is on screen: that turn, hidden in its own session, stops waiting for it
// and tries its saved login once, as it does on screen, and one notice says
// how to try again.
tmuxTest(
  "a sign-in code that expires after /fork lets the turn that waited for it try its saved login in its own session",
  async () => {
    const held: { expire?: () => void } = {};
    const tracePath = await openForkQuestionOverSignInWait("fx-tui-fork-over-sign-in-expiry-", { heldDeviceCode: held });
    await session.sendKeys("n");
    const forked = await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("fx 2/2"), TIMEOUT);
    const originalId = forkSourceId(forked);
    await waitForTrace(tracePath, "instance_launched");
    expect(completionRequestsWith("FORK_SIGN_IN_CHILD_DONE")).toHaveLength(1);

    held.expire!();
    await session.waitForText("Press Enter to retry with your current login", TIMEOUT);
    await waitForTrace(tracePath, "sign-in code expired; the waiting request tries its saved login");
    await waitUntil(() => completionRequestsWith("FORK_SIGN_IN_CHILD_DONE").length >= 2, "the waiting turn's try of its saved login");
    const sent = completionRequestsWith("FORK_SIGN_IN_CHILD_DONE");
    expect(sent).toHaveLength(2);
    expect(sent[1]!.headers.get("x-session-id")).toBe(originalId);
    await waitUntil(() => savedText(home!, originalId).includes("FORK_SIGN_IN_RETRIED_DONE"), "the original session's saved reply");

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("run /login to try again");
    expect(scrollback.match(/The Vercel sign-in code expired/g) ?? []).toHaveLength(1);
    const forkIds = rootSessionIds(home!).filter((id) => id !== originalId);
    expect(forkIds).toHaveLength(1);
    expect(gateway!.requests.filter((request) => request.headers.get("x-session-id") === forkIds[0])).toHaveLength(0);
    await expectBothInstancesListed();
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

/** A Codex reply with `text`. */
function codexTextReply(text: string): Response {
  return new Response(
    `data: ${JSON.stringify({ type: "response.output_text.delta", delta: text })}\n\n` +
      'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":4,"output_tokens":2}}}\n\n',
    { headers: { "content-type": "text/event-stream" } },
  );
}

/** A Codex reply that calls tool `name` with `input`. */
function codexToolCallReply(callId: string, name: string, input: object): Response {
  return new Response(
    `data: ${JSON.stringify({ type: "response.output_item.added", output_index: 0, item: { type: "function_call", call_id: callId, name } })}\n\n` +
      `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 0, arguments: JSON.stringify(input) })}\n\n` +
      'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
    { headers: { "content-type": "text/event-stream" } },
  );
}

// A fork on another provider: the first turns ran on Codex, the person
// switched to AI Gateway, and a turn there waits for its Vercel sign-in under
// `/fork`. The fork, opened before the Gateway turn, runs on Codex. The
// completed sign-in switches the fork to AI Gateway in its own session, with a
// Gateway model, and leaves the first instance's selection alone, and the
// waiting turn goes on in its own session.
tmuxTest(
  "a Vercel sign-in completed after /fork switches a Codex fork in its own session and sends the waiting Gateway turn again",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-fork-cross-provider-sign-in-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => (refreshArrived = resolve));
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => (releaseRefresh = resolve));
    let releaseChild!: () => void;
    const childReleased = new Promise<void>((resolve) => (releaseChild = resolve));
    let reportRequests = 0;
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (body.includes("CROSS_CHILD_DONE")) {
        reportRequests += 1;
        if (reportRequests === 1) return Response.json({ error: { message: "token expired" } }, { status: 401 });
        return fakeGatewaySse([
          { type: "text-delta", id: "retried", delta: "CROSS_RETRIED_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: "second", delta: "CROSS_SECOND_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    chatgptOauth = startFakeChatGptOAuth({
      responsesHandler: async (body) => {
        if (!body.includes("CROSS_MAIN_TASK")) {
          await childReleased;
          return codexTextReply("CROSS_CHILD_DONE");
        }
        if (!body.includes('"main_call_1"')) {
          return codexToolCallReply("main_call_1", "subagent", { request: { action: "message", agent: "helper", message: "CROSS_CHILD_TASK" } });
        }
        return codexTextReply("CROSS_MAIN_DONE");
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n", { mode: 0o600 });
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      ...chatgptOauth.env,
      AI_GATEWAY_API_KEY: undefined,
      FX_MODEL: undefined,
      FX_TRACE_SCOPES: "input,auth,host,recovery,provider",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("CROSS_MAIN_TASK");
    await session.waitForText("CROSS_MAIN_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    // The saved login's team list opens; Enter picks its first team.
    await session.sendText("/provider vercel oauth");
    await session.waitForText("vercel-labs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Switched to Vercel AI Gateway", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("CROSS_SECOND");
    await session.waitForText("CROSS_SECOND_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/fork");
    await session.waitForText("enter fork", TIMEOUT);
    // Up from the row below the newest prompt to that prompt (D119).
    await session.sendKeys("Up");
    await session.sendKeys("Enter");
    await session.waitForText("Bring 1 subagent into the fork?", TIMEOUT);
    releaseChild();
    await arrived;
    releaseRefresh();
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await waitForTrace(tracePath, "request waits for sign-in source=fx_login");
    expect(reportRequests).toBe(1);

    await session.sendKeys("n");
    const forked = await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"), TIMEOUT);
    const originalId = forkSourceId(forked);
    await waitForTrace(tracePath, "instance_launched");
    const forkFooter = () => session!.capturePane().then((pane) => pane.split("\n").find((line) => line.includes("fx 2/2")) ?? "");

    await session.sendKeys("Enter");
    await session.waitForText("Vercel Labs (vercel-labs)", TIMEOUT);
    await waitForTrace(tracePath, "signed in; continuing the waiting request");
    await waitUntil(() => reportRequests >= 2, "the waiting turn's second request");
    const sent = completionRequestsWith("CROSS_CHILD_DONE");
    expect(sent).toHaveLength(2);
    expect(sent[1]!.headers.get("x-session-id")).toBe(originalId);
    await waitUntil(() => savedText(home!, originalId).includes("CROSS_RETRIED_DONE"), "the original session's saved reply");

    // The fork runs AI Gateway with a Gateway model, saved with its session.
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("the selection could not be saved");
    expect(readFileSync(tracePath, "utf8")).not.toContain("runtime switch persistence failed");
    const savedSettings = JSON.parse(readFileSync(join(home!, ".fx", "settings.json"), "utf8"));
    expect(savedSettings.provider).toBe("gateway");
    expect(savedSettings.models.gateway).toBe(FAKE_GATEWAY_MODEL);
    const footer = await forkFooter();
    expect(footer).not.toContain("gpt-5.6-sol");
    expect(footer).toContain("gpt-5");
    const forkIds = rootSessionIds(home!).filter((id) => id !== originalId);
    expect(forkIds).toHaveLength(1);
    expect(savedText(home!, forkIds[0]!)).not.toContain("CROSS_RETRIED_DONE");
    await expectBothInstancesListed();
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// The same rule on Codex: a turn on Codex waits for its Codex sign-in under
// `/fork`, and the fork, on Codex too, is on screen when the sign-in
// completes. The sign-in renews the credential that turn sends with and
// switches nothing, so it needs no model list: the turn goes on in its own
// session even while the model list does not answer.
tmuxTest(
  "a Codex sign-in completed after /fork renews the turn that waited for it while the model list does not answer",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-fork-over-codex-sign-in-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => (refreshArrived = resolve));
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => (releaseRefresh = resolve));
    let releaseChild!: () => void;
    const childReleased = new Promise<void>((resolve) => (releaseChild = resolve));
    let catalogDown = false;
    const reportBodies: string[] = [];
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth({
      rejectRefresh: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
      modelsResponse: async () => {
        if (!catalogDown) return;
        return Response.json({ error: { message: "unavailable" } }, { status: 503 });
      },
      responsesHandler: async (body) => {
        if (body.includes("FORK_CODEX_CHILD_DONE")) {
          reportBodies.push(body);
          if (reportBodies.length === 1) return Response.json({ error: { message: "expired ChatGPT token" } }, { status: 401 });
          return codexTextReply("FORK_CODEX_RETRIED_DONE");
        }
        if (!body.includes("FORK_CODEX_MAIN_TASK")) {
          await childReleased;
          return codexTextReply("FORK_CODEX_CHILD_DONE");
        }
        if (body.includes("FORK_CODEX_SECOND")) return codexTextReply("FORK_CODEX_SECOND_DONE");
        if (!body.includes('"main_call_1"')) {
          return codexToolCallReply("main_call_1", "subagent", { request: { action: "message", agent: "helper", message: "FORK_CODEX_CHILD_TASK" } });
        }
        return codexTextReply("FORK_CODEX_MAIN_DONE");
      },
    });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n", { mode: 0o600 });
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
      ...chatgptOauth.env,
      FX_MODEL: undefined,
      FX_TRACE_SCOPES: "input,auth,host,recovery,provider",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("FORK_CODEX_MAIN_TASK");
    await session.waitForText("FORK_CODEX_MAIN_DONE", TIMEOUT);
    await session.sendText("FORK_CODEX_SECOND");
    await session.waitForText("FORK_CODEX_SECOND_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/fork");
    await session.waitForText("enter fork", TIMEOUT);
    // Up from the row below the newest prompt to that prompt (D119).
    await session.sendKeys("Up");
    await session.sendKeys("Enter");
    await session.waitForText("Bring 1 subagent into the fork?", TIMEOUT);
    releaseChild();
    await arrived;
    releaseRefresh();
    await waitForTrace(tracePath, "request waits for sign-in source=chatgpt_subscription");
    expect(reportBodies).toHaveLength(1);

    await session.sendKeys("n");
    const forked = await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("fx 2/2"), TIMEOUT);
    const originalId = forkSourceId(forked);
    await waitForTrace(tracePath, "instance_launched");

    catalogDown = true;
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForText("Signed in with Codex.", TIMEOUT);
    await waitForTrace(tracePath, "signed in; continuing the waiting request");
    await waitUntil(() => reportBodies.length >= 2, "the waiting turn's second request");
    expect(reportBodies).toHaveLength(2);
    await waitUntil(() => savedText(home!, originalId).includes("FORK_CODEX_RETRIED_DONE"), "the original session's saved reply");
    // No provider switch ran, so the model list that did not answer stopped
    // nothing; the warmup that follows a new credential may still ask for it.
    expect(readFileSync(tracePath, "utf8")).not.toContain("catalog rejected provider=codex");
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("Subscription sign-in completed");
    const forkIds = rootSessionIds(home!).filter((id) => id !== originalId);
    expect(forkIds).toHaveLength(1);
    expect(savedText(home!, forkIds[0]!)).not.toContain("FORK_CODEX_RETRIED_DONE");
    const footer = (await session.capturePane()).split("\n").find((line) => line.includes("fx 2/2"));
    expect(footer).toContain("gpt-5.6-sol");
    await expectBothInstancesListed();
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// A Codex sign-in that a hidden turn waits for, with the fork on screen on
// AI Gateway: the sign-in tries to switch the fork to Codex, and that switch
// fails on a model list that answers 503. The saved login is all the hidden
// turn waits for, so it still goes on in its own session, and the fork stays
// on AI Gateway.
tmuxTest(
  "a Codex sign-in completed after /fork sends the hidden Codex turn again when the Gateway fork cannot switch",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-fork-gateway-over-codex-sign-in-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => (refreshArrived = resolve));
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => (releaseRefresh = resolve));
    let releaseChild!: () => void;
    const childReleased = new Promise<void>((resolve) => (releaseChild = resolve));
    let catalogDown = false;
    const reportBodies: string[] = [];
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (!body.includes("SWITCH_FAILS_MAIN_TASK")) {
        await childReleased;
        return fakeGatewaySse([
          { type: "text-delta", id: "child_done", delta: "SWITCH_FAILS_CHILD_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }
      if (!body.includes('"main_call_1"')) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "helper", message: "SWITCH_FAILS_CHILD_TASK" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: "main_done", delta: "SWITCH_FAILS_MAIN_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    chatgptOauth = startFakeChatGptOAuth({
      rejectRefresh: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
      modelsResponse: async () => {
        if (!catalogDown) return;
        return Response.json({ error: { message: "unavailable" } }, { status: 503 });
      },
      responsesHandler: async (body) => {
        if (body.includes("SWITCH_FAILS_CHILD_DONE")) {
          reportBodies.push(body);
          if (reportBodies.length === 1) return Response.json({ error: { message: "expired ChatGPT token" } }, { status: 401 });
          return codexTextReply("SWITCH_FAILS_RETRIED_DONE");
        }
        if (body.includes("SWITCH_FAILS_SECOND")) return codexTextReply("SWITCH_FAILS_SECOND_DONE");
        return codexTextReply("SWITCH_FAILS_OTHER");
      },
    });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "gateway", models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" } }) + "\n",
      { mode: 0o600 },
    );
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
      ...chatgptOauth.env,
      FX_MODEL: undefined,
      FX_TRACE_SCOPES: "input,auth,host,recovery,provider",
    });
    await session.waitForComposer(TIMEOUT);
    // The first turn, on AI Gateway, hands a task to a subagent, which
    // reports after the person switched to Codex.
    await session.sendText("SWITCH_FAILS_MAIN_TASK");
    await session.waitForText("SWITCH_FAILS_MAIN_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/provider codex");
    await session.waitForText("Switched to Codex", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("SWITCH_FAILS_SECOND");
    await session.waitForText("SWITCH_FAILS_SECOND_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/fork");
    await session.waitForText("enter fork", TIMEOUT);
    // Up from the row below the newest prompt to that prompt (D119).
    await session.sendKeys("Up");
    await session.sendKeys("Enter");
    await session.waitForText("Bring 1 subagent into the fork?", TIMEOUT);
    releaseChild();
    await arrived;
    releaseRefresh();
    await waitForTrace(tracePath, "request waits for sign-in source=chatgpt_subscription");
    expect(reportBodies).toHaveLength(1);

    await session.sendKeys("n");
    const forked = await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("fx 2/2"), TIMEOUT);
    const originalId = forkSourceId(forked);
    await waitForTrace(tracePath, "instance_launched");
    const forkFooter = () => session!.capturePane().then((pane) => pane.split("\n").find((line) => line.includes("fx 2/2")) ?? "");
    expect(await forkFooter()).not.toContain("gpt-5.6-sol");

    catalogDown = true;
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForText("Subscription sign-in completed", TIMEOUT);
    await waitForTrace(tracePath, "signed in; continuing the waiting request");
    await waitUntil(() => reportBodies.length >= 2, "the hidden turn's second request");
    expect(reportBodies).toHaveLength(2);
    await waitUntil(() => savedText(home!, originalId).includes("SWITCH_FAILS_RETRIED_DONE"), "the original session's saved reply");

    // The fork stays on AI Gateway, and its history holds no reply of the
    // hidden turn's.
    expect(await forkFooter()).not.toContain("gpt-5.6-sol");
    const forkIds = rootSessionIds(home!).filter((id) => id !== originalId);
    expect(forkIds).toHaveLength(1);
    expect(savedText(home!, forkIds[0]!)).not.toContain("SWITCH_FAILS_RETRIED_DONE");
    expect(readFileSync(tracePath, "utf8").match(/signed in; continuing the waiting request/g) ?? []).toHaveLength(1);
    await expectBothInstancesListed();
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// The same wait after the fork on screen sent a Gateway turn, so the app's
// selected credential is the fork's Gateway key. The Codex sign-in issues a
// new token and the server refuses the old one. The hidden turn's renewal is
// its own Codex login, not the fork's, so the turn sends the new token in its
// own session whether the fork's switch to Codex fails on a model list that
// answers 503 or applies after a delayed answer, and nothing needs the person
// again. The same holds when the fork runs on an fx login with no Gateway key
// and signs out of it before the Codex sign-in, which leaves no selected
// credential at all.
for (const fork of ["gateway-key", "fx-login-signed-out"] as const) for (const mode of ["503", "200-delayed"] as const) {
  tmuxTest(
    fork === "gateway-key"
      ? `a Codex sign-in after the Gateway fork sent a turn sends the hidden Codex turn again with the new token (models ${mode})`
      : `a Codex sign-in after the Gateway fork signed out of its fx login sends the hidden Codex turn again with the new token (models ${mode})`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-fork-gateway-turn-codex-sign-in-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const tracePath = join(home, "trace.log");
      let refreshArrived!: () => void;
      const arrived = new Promise<void>((resolve) => (refreshArrived = resolve));
      let releaseRefresh!: () => void;
      const released = new Promise<void>((resolve) => (releaseRefresh = resolve));
      let releaseChild!: () => void;
      const childReleased = new Promise<void>((resolve) => (releaseChild = resolve));
      let signedIn = false;
      const newToken = chatgptAccessToken("acct_e2e", "rotated");
      const reportAuths: string[] = [];
      let hiddenRetried!: () => void;
      const retried = new Promise<void>((resolve) => (hiddenRetried = resolve));
      gateway = startDynamicFakeGateway(async (body) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
        if (body.includes("ROTATED_FORK_TURN")) {
          return fakeGatewaySse([
            { type: "text-delta", id: "fork_turn", delta: "ROTATED_FORK_TURN_DONE" },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]);
        }
        if (!body.includes("ROTATED_MAIN_TASK")) {
          await childReleased;
          return fakeGatewaySse([
            { type: "text-delta", id: "child_done", delta: "ROTATED_CHILD_DONE" },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]);
        }
        if (!body.includes('"main_call_1"')) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: "main_call_1",
              toolName: "subagent",
              input: { request: { action: "message", agent: "helper", message: "ROTATED_CHILD_TASK" } },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewaySse([
          { type: "text-delta", id: "main_done", delta: "ROTATED_MAIN_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
      chatgptOauth = startFakeChatGptOAuth({
        rejectRefresh: true,
        codeGrantAccessToken: newToken,
        beforeRefreshResponse: async () => {
          refreshArrived();
          await released;
        },
        modelsResponse: async () => {
          if (!signedIn) return;
          if (mode === "503") return Response.json({ error: { message: "unavailable" } }, { status: 503 });
          // The model list answers late: after the hidden turn sent again,
          // so the fork's switch applies only once the sign-in continued it.
          await retried;
        },
        responsesHandler: async (body, authorization) => {
          const sent = authorization === `Bearer ${newToken}` ? "NEW" : authorization === `Bearer ${chatgptOauth!.accessToken}` ? "OLD" : "OTHER";
          if (body.includes("ROTATED_CHILD_DONE")) {
            reportAuths.push(sent);
            if (reportAuths.length === 2) hiddenRetried();
            // The first try's token expired; once the sign-in rotated it,
            // only the new token is taken.
            if (sent !== "NEW") return Response.json({ error: { message: "expired ChatGPT token" } }, { status: 401 });
            return codexTextReply("ROTATED_RETRIED_DONE");
          }
          if (body.includes("ROTATED_SECOND")) return codexTextReply("ROTATED_SECOND_DONE");
          return codexTextReply("ROTATED_OTHER");
        },
      });
      writeSeededChatGptLogin(home, chatgptOauth.accessToken);
      const fxLogin = fork === "fx-login-signed-out";
      if (fxLogin) {
        oauth = startFakeOAuth("unused-token");
        writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
      }
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({
          provider: "gateway",
          ...(fxLogin ? { credential_source: "fx_login" } : {}),
          models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" },
        }) + "\n",
        { mode: 0o600 },
      );
      session = await startFx(home, stderrPath, gateway, fxLogin ? oauth!.issuerUrl : undefined, tracePath, {
        ...chatgptOauth.env,
        ...(fxLogin ? { AI_GATEWAY_API_KEY: undefined } : {}),
        FX_MODEL: undefined,
        FX_TRACE_SCOPES: "input,auth,host,recovery,provider,gateway",
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("ROTATED_MAIN_TASK");
      await session.waitForText("ROTATED_MAIN_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/provider codex");
      await session.waitForText("Switched to Codex", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("ROTATED_SECOND");
      await session.waitForText("ROTATED_SECOND_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/fork");
      await session.waitForText("enter fork", TIMEOUT);
      // Up from the row below the newest prompt to that prompt (D119).
      await session.sendKeys("Up");
      await session.sendKeys("Enter");
      await session.waitForText("Bring 1 subagent into the fork?", TIMEOUT);
      releaseChild();
      await arrived;
      releaseRefresh();
      await waitForTrace(tracePath, "request waits for sign-in source=chatgpt_subscription");
      expect(reportAuths).toEqual(["OLD"]);

      await session.sendKeys("n");
      const forked = await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("fx 2/2"), TIMEOUT);
      const originalId = forkSourceId(forked);
      await waitForTrace(tracePath, "instance_launched");
      // The fork closes the Codex sign-in and sends a Gateway turn, so the
      // selected credential is the Gateway key.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Authorize with Codex") && pane.includes("fx 1 needs you · fx 2/2"), TIMEOUT);
      await session.sendKeys("C-u");
      await session.sendText("ROTATED_FORK_TURN");
      await session.waitForText("ROTATED_FORK_TURN_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      if (fxLogin) {
        // No Gateway key stands behind the fx login, so the sign-out leaves
        // no selected credential.
        await session.sendText("/logout vercel");
        await session.waitForText("Signed out of fx.", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
      }

      signedIn = true;
      await session.sendText("/login");
      await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"), TIMEOUT);
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await completeDisplayedCodexLogin(session, chatgptOauth);
      await waitForTrace(tracePath, "signed in; continuing the waiting request");
      await waitUntil(() => reportAuths.length >= 2, "the hidden turn's second request");
      await waitUntil(() => savedText(home!, originalId).includes("ROTATED_RETRIED_DONE"), "the original session's saved reply");
      expect(reportAuths).toEqual(["OLD", "NEW"]);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain("err=CredentialAuthorityChanged");
      expect(trace.match(/signed in; continuing the waiting request/g) ?? []).toHaveLength(1);
      expect(trace.match(/request waits for sign-in/g) ?? []).toHaveLength(1);
      const forkIds = rootSessionIds(home!).filter((id) => id !== originalId);
      expect(forkIds).toHaveLength(1);
      expect(savedText(home!, forkIds[0]!)).not.toContain("ROTATED_RETRIED_DONE");
      const footerOf = (text: string) => text.split("\n").find((line) => line.includes("fx 2/2")) ?? "";
      // The fork stays on AI Gateway when its switch fails, and runs Codex
      // once the late model list answered.
      const pane = await session.waitForPane(
        (text) => footerOf(text) !== "" && !text.includes("needs you") && (mode === "503" || footerOf(text).includes("gpt-5.6-sol")),
        TIMEOUT,
      );
      if (mode === "503") expect(footerOf(pane)).not.toContain("gpt-5.6-sol");
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

// A hidden turn's wait for a sign-in lifts no admission of the fork on
// screen: while the fork's own provider switch prepares, a Vercel sign-in
// there is refused, as it is with no turn waiting, and opens no second
// device code.
tmuxTest(
  "a Vercel sign-in on the fork waits for the fork's provider preparation while a hidden turn waits for that sign-in",
  async () => {
    const traceDir = mkdtempSync(join(tmpdir(), "fx-tui-fork-sign-in-trace-"));
    try {
      let modelsArrived!: () => void;
      const modelsHeld = new Promise<void>((resolve) => (modelsArrived = resolve));
      let releaseModels!: () => void;
      const modelsReleased = new Promise<void>((resolve) => (releaseModels = resolve));
      let holdModels = false;
      chatgptOauth = startFakeChatGptOAuth({
        modelsResponse: async () => {
          if (!holdModels) return;
          modelsArrived();
          await modelsReleased;
        },
      });
      // The sign-in's device code is never approved, so the saved fx login
      // stays unusable and a Vercel sign-in on the fork opens a device code.
      const tracePath = await openForkQuestionOverSignInWait("fx-tui-fork-sign-in-past-preparation-", {
        env: { ...chatgptOauth.env, TMPDIR: traceDir },
        heldDeviceCode: {},
      });
      writeSeededChatGptLogin(home!, chatgptOauth.accessToken);
      await session.sendKeys("n");
      await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("Sign in with Vercel"), TIMEOUT);
      await waitForTrace(tracePath, "instance_launched");
      // Esc closes the sign-in on the fork's screen; the first instance's
      // turn still waits for it.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Sign in with Vercel") && pane.includes("fx 1 needs you · fx 2/2"), TIMEOUT);
      // The fork's composer holds its restored prompt.
      await session.sendKeys("C-u");
      const deviceStarts = () => oauth!.requests.filter((request) => request.path === "/oauth/device").length;
      expect(deviceStarts()).toBe(1);

      holdModels = true;
      await session.sendText("/provider codex");
      await modelsHeld;
      await session.sendText("/provider vercel oauth");
      const before = new Set(traceReportNames(traceDir));
      await session.sendText("/trace");
      const report = await waitForNewTraceReport(traceDir, before);
      const refused = report.all("sign_in_event").filter((event) => event.detail === "outcome=refused provider=gateway reason=preparation");
      expect(refused).toHaveLength(1);
      expect(deviceStarts()).toBe(1);
      expect(readFileSync(tracePath, "utf8")).not.toContain("signed in; continuing the waiting request");
      releaseModels();
      await session.waitForText("Switched to Codex", TIMEOUT);
      expect(deviceStarts()).toBe(1);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      rmSync(traceDir, { recursive: true, force: true });
    }
  },
  60_000,
);

// Ctrl+C under the question ends the waiting turn, as it does without a
// fork, so the fork switches in place and the sign-in sends nothing.
tmuxTest(
  "Ctrl+C under /fork's question cancels the turn that waits for a sign-in, and the fork stays in place",
  async () => {
    const tracePath = await openForkQuestionOverSignInWait("fx-tui-fork-over-sign-in-ctrl-c-");
    await session.sendKeys("C-c");
    await waitForTrace(tracePath, "event=user_cancel");
    await session.sendKeys("n");
    await session.waitForPane((pane) => pane.includes("session forked") && pane.includes("Vercel team · Search:"), TIMEOUT);
    await session.sendKeys("Enter");
    const signedIn = await session.waitForText("Using Vercel team Vercel Labs", TIMEOUT);
    expect(signedIn).not.toContain("fx 2/2");
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("instance_launched");
    expect(trace).not.toContain("signed in; continuing the waiting request");
    expect(completionRequestsWith("FORK_SIGN_IN_CHILD_DONE")).toHaveLength(1);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "/fork with no turn waiting for a sign-in switches to the fork in place",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-fork-in-place-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    gateway = startFakeGateway([fakeGatewayFinalText("FORK_IN_PLACE_FIRST_DONE"), fakeGatewayFinalText("FORK_IN_PLACE_SECOND_DONE")]);
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, { FX_TRACE_SCOPES: "input,host,session" });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("FORK_IN_PLACE_FIRST");
    await session.waitForText("FORK_IN_PLACE_FIRST_DONE", TIMEOUT);
    await session.sendText("FORK_IN_PLACE_SECOND");
    await session.waitForText("FORK_IN_PLACE_SECOND_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/fork");
    await session.waitForText("enter fork", TIMEOUT);
    // Up from the row below the newest prompt to that prompt (D119).
    await session.sendKeys("Up");
    await session.sendKeys("Enter");
    const forked = await session.waitForText("session forked", TIMEOUT);
    expect(forked).not.toContain("fx 2/2");
    expect(readFileSync(tracePath, "utf8")).not.toContain("instance_launched");
    expect(rootSessionIds(home)).toHaveLength(2);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// The terminal's own paste event (OSC 5522) on that sign-in's key field
// goes where a bracketed paste goes: to the key field on top, and the agent
// list under it stays open with its search.
tmuxTest(
  "a terminal paste event on a key field that opens over the agent list fills the field and keeps the list",
  async () => {
    const tracePath = await openSignInOverAgentList("fx-tui-signin-over-agents-paste-event-", "input,auth,clipboard");
    // Ctrl+C goes back to the picker's setup step and stops no turn, so the
    // request that waits for the sign-in still waits. From there, Connections
    // opens the Gemini key field, still over the list.
    await session.sendKeys("C-c");
    const setup = await session.waitForPane((pane) => pane.includes("› Vercel team") && pane.includes("Credential source"), TIMEOUT);
    expect(setup).not.toContain("press ctrl+c again to exit");
    for (const row of ["› Model provider", "› Connections"]) {
      await session.sendKeys("Up");
      await session.waitForText(row, TIMEOUT);
    }
    await session.sendKeys("Enter");
    await session.waitForText("› Vercel account", TIMEOUT);
    for (const row of ["› Sign in with Google", "› Gemini API key"]) {
      await session.sendKeys("Down");
      await session.waitForText(row, TIMEOUT);
    }
    await session.sendKeys("Enter");
    await session.waitForText("Paste or type a key", TIMEOUT);

    // fx asks for the text only once it read the event, so the reply goes
    // after the trace line that says it did.
    const toHex = (seq: string) => Array.from(Buffer.from(seq, "latin1"), (b) => b.toString(16).padStart(2, "0"));
    const packet = (body: string) => toHex(`\x1b]5522;${body}\x1b\\`);
    await session.sendHexBytes([
      ...packet("type=read:status=OK:pw=c2VjcmV0MTIz"),
      ...packet(`type=read:status=DATA:mime=Lg==;${Buffer.from("text/plain").toString("base64")}`),
      ...packet("type=read:status=DONE"),
    ]);
    await waitForTrace(tracePath, "paste event outcome=paste_event");
    const key = "vck_paste_event_key";
    await session.sendHexBytes([
      ...packet("type=read:status=OK"),
      ...packet(`type=read:status=DATA:mime=${Buffer.from("text/plain").toString("base64")};${Buffer.from(key).toString("base64")}`),
      ...packet("type=read:status=DONE"),
    ]);
    await waitForTrace(tracePath, `paste end owner=auth_picker bytes=${key.length}`);

    // The field holds the whole key, masked, and the list's search is still
    // the composer under it.
    const pane = await session.waitForPane(
      (text) => text.includes("Paste your Gemini API key") && text.includes(`┃ ${"•".repeat(key.length)}`),
      TIMEOUT,
    );
    expect(pane).not.toContain(key);
    const composerLines = pane.split("\n").filter((line) => line.startsWith("┃"));
    expect(composerLines.at(-1)?.trim()).toBe("┃ main");
    expect(readFileSync(tracePath, "utf8")).not.toContain("paste event dropped");
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// A subagent's wait card covers the team picker and takes its keys, so the
// hint row under the card names none of the picker's keys. Esc answers the
// card, and the picker comes back with its hint.
tmuxTest(
  "a wait card over the team picker hides the picker's hint until the card goes",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-card-over-team-picker-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => {
      refreshArrived = resolve;
    });
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    let releaseRefusal!: () => void;
    const refusalHeld = new Promise<void>((resolve) => {
      releaseRefusal = resolve;
    });
    // Main hands a task to a subagent, whose request is refused once the
    // test lets it. Main's next prompt is refused for its token.
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (body.includes("CARD_HINT_SIGN_IN_TRIGGER")) {
        return Response.json({ error: { message: "token expired" } }, { status: 401 });
      }
      if (!body.includes("CARD_HINT_MAIN_TASK")) {
        await refusalHeld;
        return Response.json({ error: { message: "bad request from test", type: "invalid_request_error" } }, { status: 400 });
      }
      if (!body.includes('"main_call_1"')) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "helper", message: "CARD_HINT_CHILD_TASK" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: "main_done", delta: "CARD_HINT_MAIN_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "input,auth,shutdown",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("CARD_HINT_MAIN_TASK");
    await session.waitForText("CARD_HINT_MAIN_DONE", TIMEOUT);

    const pickerHint = "type to search     ↑↓ navigate     enter use     esc back";
    await session.sendText("CARD_HINT_SIGN_IN_TRIGGER");
    await arrived;
    releaseRefresh();
    await session.waitForPane((pane) => pane.includes("Vercel team · Search:") && pane.includes(pickerHint), TIMEOUT);

    releaseRefusal();
    const card = await session.waitForPane((pane) => pane.includes(cardOf("helper")) && pane.includes("Change model"), TIMEOUT);
    expect(card).not.toContain("Vercel team · Search:");
    expect(card).not.toContain("type to search");
    expect(card).not.toContain("enter use");

    await session.sendKeys("Escape");
    const back = await session.waitForPane(
      (pane) => !pane.includes(cardOf("helper")) && pane.includes("Vercel team · Search:"),
      TIMEOUT,
    );
    expect(back).toContain(pickerHint);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

/** A model reply that stays open until `finish`, and records whether fx
 * closed it first, as a cancelled request does. */
function heldMainReply() {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  let timer: ReturnType<typeof setInterval> | undefined;
  let cancelled = false;
  let finished = false;
  const stop = () => {
    if (timer) clearInterval(timer);
    timer = undefined;
  };
  const response = new Response(
    new ReadableStream<Uint8Array>({
      start(value) {
        controller = value;
        const keepAlive = () => {
          if (finished || cancelled) return;
          try {
            value.enqueue(encoder.encode(": hold-response\n\n"));
          } catch {
            cancelled = true;
            stop();
          }
        };
        keepAlive();
        timer = setInterval(keepAlive, 50);
      },
      cancel() {
        cancelled = true;
        stop();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
  return {
    response,
    get cancelled() {
      return cancelled;
    },
    finish(text: string) {
      if (finished || cancelled || !controller) throw new Error("the held reply is not open");
      finished = true;
      stop();
      controller.enqueue(encoder.encode(
        `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n` +
          `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\ndata: [DONE]\n\n`,
      ));
      controller.close();
    },
  };
}

// The card's Sign in opens a subagent's sign-in, and its team list shows over
// main's running turn. Ctrl+C there steps the picker back, as Esc does, and
// never reaches main's turn: main's request stays open, and its reply lands.
tmuxTest(
  "Ctrl+C on a subagent's team list over main's running turn closes the list, and main's request stays open",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-list-ctrl-c-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    const mainReply = heldMainReply();
    let mainHeld = false;
    let mainArrived!: () => void;
    const mainOpen = new Promise<void>((resolve) => {
      mainArrived = resolve;
    });
    let releaseRefusal!: () => void;
    const refusalHeld = new Promise<void>((resolve) => {
      releaseRefusal = resolve;
    });
    // Main hands a task to a subagent, and its next request stays open. The
    // subagent's request is refused once main's is open. A later request of
    // main's, such as for the subagent's message, gets a reply at once.
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (!body.includes("TEAM_STOP_MAIN_TASK")) {
        await refusalHeld;
        return Response.json({ error: { message: "bad request from test", type: "invalid_request_error" } }, { status: 400 });
      }
      if (!body.includes('"main_call_1"')) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "signer", message: "TEAM_STOP_CHILD_TASK" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (mainHeld) return fakeGatewayFinalText("TEAM_STOP_MAIN_LATER");
      mainHeld = true;
      mainArrived();
      return mainReply.response;
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [
        { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" },
        { id: "team_beta", slug: "beta-team", name: "Beta Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_alpha");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "input,auth",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("TEAM_STOP_MAIN_TASK");
    await mainOpen;
    releaseRefusal();
    const card = await session.waitForPane((pane) => pane.includes(cardOf("signer")) && pane.includes("Sign in"), TIMEOUT);
    const signIn = card.split("\n").map((line) => line.match(/^\s*(?:[▸›>]\s*)?(\d)\.?\s+(.*)$/))
      .find((match) => match?.[2].includes("Sign in"));
    if (!signIn) throw new Error(`no Sign in option in:\n${card}`);
    await session.sendKeys(signIn[1]);
    await session.waitForPane((pane) => pane.includes("Vercel team · Search:") && pane.includes("Beta Team"), TIMEOUT);

    await session.sendKeys("C-c");
    const stepped = await session.waitForPane(
      (pane) => !pane.includes("Vercel team · Search:") || pane.includes("Cancelled"),
      TIMEOUT,
    );
    expect(stepped).not.toContain("Vercel team · Search:");
    expect(stepped).not.toContain("Cancelled");
    expect(stepped).not.toContain("ctrl+c again");
    expect(mainReply.cancelled).toBe(false);

    // The picker's first screen closes on the next Ctrl+C, and the subagent,
    // which still waits, lends its card again.
    await session.sendKeys("C-c");
    const closed = await session.waitForPane((pane) => pane.includes(cardOf("signer")), TIMEOUT);
    expect(closed).not.toContain("Cancelled");
    expect(closed).not.toContain("ctrl+c again");
    expect(mainReply.cancelled).toBe(false);

    // Main's request was never cancelled, so its reply lands.
    mainReply.finish("TEAM_STOP_MAIN_DONE");
    await session.waitForText("TEAM_STOP_MAIN_DONE", TIMEOUT);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// Main's own sign-in waits for its code when a subagent's card covers it. The
// card's Sign in starts no second sign-in: the open one serves the subagent's
// wait, so the card goes back and the same code shows, and the team chosen
// there continues main's request. The subagent still waits, so its card
// comes back once the sign-in closes.
tmuxTest(
  "a card's Sign in over the sign-in main opened shows that sign-in, starts no second one, and its team choice continues main's request",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-card-sign-in-over-open-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let releaseRefusal!: () => void;
    const refusalHeld = new Promise<void>((resolve) => {
      releaseRefusal = resolve;
    });
    let triggers = 0;
    // Main hands a task to a subagent, whose request is refused once the test
    // lets it. Main's next prompt is refused for its token once, and then
    // answered.
    gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (body.includes("ADOPT_SIGN_IN_TRIGGER")) {
        triggers += 1;
        if (triggers === 1) return Response.json({ error: { message: "token expired" } }, { status: 401 });
        return fakeGatewayFinalText("ADOPT_TRIGGER_DONE");
      }
      if (!body.includes("ADOPT_MAIN_TASK")) {
        await refusalHeld;
        return Response.json({ error: { message: "bad request from test", type: "invalid_request_error" } }, { status: 400 });
      }
      if (!body.includes('"main_call_1"')) {
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "main_call_1",
            toolName: "subagent",
            input: { request: { action: "message", agent: "signer", message: "ADOPT_CHILD_TASK" } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewayFinalText("ADOPT_MAIN_DONE");
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    let approved = false;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      rejectRefreshGrant: true,
      approveDeviceCode: () => approved,
      teams: [
        { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
        { id: "team_456", slug: "other-team", name: "Other Team" },
      ],
    });
    const deviceCodesIssued = () => oauth!.requests.filter((request) => request.path === "/oauth/device").length;
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "input,auth,host",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ADOPT_MAIN_TASK");
    await session.waitForText("ADOPT_MAIN_DONE", TIMEOUT);

    // Main's request waits for the sign-in it opened, on its code screen.
    await session.sendText("ADOPT_SIGN_IN_TRIGGER");
    await session.waitForText("TEST-CODE", TIMEOUT);
    expect(deviceCodesIssued()).toBe(1);

    releaseRefusal();
    const card = await session.waitForPane((pane) => pane.includes(cardOf("signer")) && pane.includes("Sign in"), TIMEOUT);
    const signIn = card.split("\n").map((line) => line.match(/^\s*(?:[▸›>]\s*)?(\d)\.?\s+(.*)$/))
      .find((match) => match?.[2].includes("Sign in"));
    if (!signIn) throw new Error(`no Sign in option in:\n${card}`);
    await session.sendKeys(signIn[1]);
    await session.waitForPane((pane) => !pane.includes(cardOf("signer")) && pane.includes("TEST-CODE"), TIMEOUT);
    expect(deviceCodesIssued()).toBe(1);

    approved = true;
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("ADOPT_TRIGGER_DONE", TIMEOUT);
    await session.waitForPane((pane) => pane.includes(cardOf("signer")) && !pane.includes("Vercel team · Search:"), TIMEOUT);
    expect(deviceCodesIssued()).toBe(1);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a Codex sign-in that opens over a card's Change model gives the draft back, and the next key is kept",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-signin-over-card-model-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => {
      refreshArrived = resolve;
    });
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    let releaseRefusal!: () => void;
    const refusalHeld = new Promise<void>((resolve) => {
      releaseRefusal = resolve;
    });
    // Main hands a task to a subagent, whose request is refused once the
    // test lets it, so its card offers "Change model".
    gateway = startDynamicFakeGateway(
      async (body) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
        if (!body.includes("CARD_MODEL_MAIN_TASK")) {
          await refusalHeld;
          return Response.json({ error: { message: "bad request from test", type: "invalid_request_error" } }, { status: 400 });
        }
        if (!body.includes('"main_call_1"')) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: "main_call_1",
              toolName: "subagent",
              input: { request: { action: "message", agent: "refuser", message: "CARD_MODEL_CHILD_TASK" } },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewaySse([
          { type: "text-delta", id: "main_done", delta: "CARD_MODEL_MAIN_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      },
      {
        models: [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
        ],
      },
    );
    chatgptOauth = startFakeChatGptOAuth({
      rejectRefresh: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
    });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken, Date.now() - 60_000);
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
      ...chatgptOauth.env,
      FX_TRACE_SCOPES: "input,auth",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("CARD_MODEL_MAIN_TASK");
    await session.waitForText("CARD_MODEL_MAIN_DONE", TIMEOUT);

    // The switch's refresh waits, so its sign-in opens later, on its own.
    await session.sendText("/provider codex");
    await arrived;
    await session.sendLiteral("keep my draft");
    await session.waitForText("keep my draft", TIMEOUT);
    releaseRefusal();
    const card = await session.waitForPane(
      (pane) => pane.includes("refuser: The provider rejected this request") && pane.includes("Change model"),
      TIMEOUT,
    );
    const cardOption = (pane: string, label: string): string => {
      const option = pane.split("\n").map((line) => line.match(/^\s*(?:[▸›>]\s*)?(\d)\.?\s+(.*)$/))
        .find((match) => match?.[2].includes(label));
      if (!option) throw new Error(`no ${label} option in:\n${pane}`);
      return option[1];
    };
    await session.sendKeys(cardOption(card, "Change model"));
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"), TIMEOUT);
    await session.sendLiteral("gp");
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model gp"), TIMEOUT);
    releaseRefresh();
    await waitForTrace(tracePath, "model picker closed and its query cleared reason=auth_picker_opened picker=agent_choice query_bytes=9");

    // The person left the picker without a choice, so the subagent's card
    // comes back, over the sign-in as a refused request card always shows,
    // with the draft given back behind it.
    const back = await session.waitForPane((pane) => pane.includes("Change model") && !pane.includes("┃ /model"), TIMEOUT);
    await session.sendKeys(cardOption(back, "Stop refuser"));

    // The sign-in ends with no key pressed in fx.
    await completeDisplayedCodexLogin(session, chatgptOauth);
    await session.waitForPane(
      (pane) => !pane.includes("Authorize with Codex") && pane.split("\n").some((line) => line.trim() === "┃ keep my draft"),
      TIMEOUT,
    );
    await session.sendLiteral("x");
    await session.waitForText("keep my draftx", TIMEOUT);
    expect(readFileSync(tracePath, "utf8")).not.toContain("discarding borrowed composer");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "[dev-experiment:hooks] a sign-in that opens while a hook holds a card's model pick lets the allowed switch reach the subagent",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-hook-gate-auth-"));
    const workspace = join(home, "ws");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(join(workspace, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    const gate = join(workspace, "allow-model-switch");
    writeFileSync(
      join(workspace, ".fx", "hooks.json"),
      JSON.stringify({
        hooks: {
          PreModelSwitch: [
            {
              hooks: [
                {
                  type: "command",
                  id: "model-waiter",
                  command: `while [ ! -f '${gate}' ]; do sleep 0.05; done`,
                },
              ],
            },
          ],
        },
      }),
    );
    // The person trusts the folder, which turns on its one hook.
    const trustRes = await runFx(["hook", "trust", "--json"], {
      cwd: workspace,
      env: { HOME: home, AI_AGENT: undefined },
      timeoutMs: TIMEOUT,
    });
    expect(trustRes.code).toBe(0);
    expect(JSON.parse(trustRes.stdout).trusted).toEqual(["model-waiter"]);

    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    let refreshArrived!: () => void;
    const arrived = new Promise<void>((resolve) => {
      refreshArrived = resolve;
    });
    let releaseRefresh!: () => void;
    const released = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    let releaseRefusal!: () => void;
    const refusalHeld = new Promise<void>((resolve) => {
      releaseRefusal = resolve;
    });

    gateway = startDynamicFakeGateway(
      async (body) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
        if (!body.includes("CARD_MODEL_MAIN_TASK")) {
          await refusalHeld;
          return Response.json({ error: { message: "bad request from test", type: "invalid_request_error" } }, { status: 400 });
        }
        if (!body.includes('"main_call_1"')) {
          return fakeGatewaySse([
            {
              type: "tool-call",
              toolCallId: "main_call_1",
              toolName: "subagent",
              input: { request: { action: "message", agent: "refuser", message: "CARD_MODEL_CHILD_TASK" } },
            },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return fakeGatewaySse([
          { type: "text-delta", id: "main_done", delta: "CARD_MODEL_MAIN_DONE" },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      },
      {
        models: [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
        ],
      },
    );
    chatgptOauth = startFakeChatGptOAuth({
      rejectRefresh: true,
      beforeRefreshResponse: async () => {
        refreshArrived();
        await released;
      },
    });
    writeSeededChatGptLogin(home, chatgptOauth.accessToken, Date.now() - 60_000);
    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      tracePath,
      {
        ...chatgptOauth.env,
        FX_TRACE_SCOPES: "input,auth,hooks,host",
      },
      workspace,
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("CARD_MODEL_MAIN_TASK");
    await session.waitForText("CARD_MODEL_MAIN_DONE", TIMEOUT);

    await session.sendText("/provider codex");
    await arrived;
    await session.sendLiteral("keep my draft");
    await session.waitForText("keep my draft", TIMEOUT);
    releaseRefusal();
    const card = await session.waitForPane(
      (pane) => pane.includes("refuser: The provider rejected this request") && pane.includes("Change model"),
      TIMEOUT,
    );
    const cardOption = (pane: string, label: string): string => {
      const option = pane.split("\n").map((line) => line.match(/^\s*(?:[▸›>]\s*)?(\d)\.?\s+(.*)$/))
        .find((match) => match?.[2].includes(label));
      if (!option) throw new Error(`no ${label} option in:\n${pane}`);
      return option[1];
    };
    await session.sendKeys(cardOption(card, "Change model"));
    await session.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"), TIMEOUT);
    await session.sendLiteral("openai/gpt-5-mini");
    await session.sendKeys("Enter");
    await session.waitForText("Checking hooks for the model change", TIMEOUT);

    // The submitted pick is the hook's now: a sign-in that opens on its own
    // while the PreModelSwitch hook holds it closes the menus, not the pick.
    releaseRefresh();
    await session.waitForText("enter reopens browser", TIMEOUT);

    // The hook allows the switch while the sign-in is open.
    writeFileSync(gate, "");
    await session.waitForPane(
      (pane) => !pane.includes("Checking hooks for the model change"),
      TIMEOUT,
    );
    // The subagent's waiting request continues on the picked model.
    await session.waitForText("refuser continues with openai/gpt-5-mini", TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    const trace = readFileSync(tracePath, "utf8");
    expect(scrollback).not.toContain("The model change was dropped");
    expect(trace).not.toContain("dropped the model change");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

/**
 * fx with `hooks` as the workspace's trusted hooks, where main asks each of
 * `children` for a task whose request the gateway refuses, one after the
 * other, so the first one's wait card shows on main's screen over the draft
 * "keep my draft" and the footer names the others. `hooks` may be built from
 * the workspace path. Returns the card's pane, the workspace, and the trace
 * path.
 */
async function startRefusedCards(
  hooks: Record<string, unknown> | ((workspace: string) => Record<string, unknown>),
  ids: string[],
  children: string[] = ["refuser"],
): Promise<{ card: string; workspace: string; tracePath: string }> {
  home = mkdtempSync(join(tmpdir(), "fx-tui-held-card-"));
  const workspace = join(home, "ws");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(join(workspace, ".fx"), { recursive: true });
  if (ids.length > 0) {
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    writeFileSync(join(workspace, ".fx", "hooks.json"), JSON.stringify({ hooks: typeof hooks === "function" ? hooks(workspace) : hooks }));
    // The person trusts the folder, which turns on every hook in it, so each hook the test names runs.
    const trusted = await runFx(["hook", "trust", "--json"], { cwd: workspace, env: { HOME: home, AI_AGENT: undefined }, timeoutMs: TIMEOUT });
    expect(trusted.code).toBe(0);
    expect(JSON.parse(trusted.stdout).trusted).toEqual(expect.arrayContaining(ids));
  }
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  // Each child's refusal waits until the test releases it, in order.
  const releases: Array<() => void> = [];
  const refusals = children.map(() => new Promise<void>((resolve) => releases.push(resolve)));
  gateway = startDynamicFakeGateway(
    async (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (!body.includes("HELD_CARD_MAIN_TASK")) {
        const index = children.findIndex((name) => body.includes(`HELD_CARD_TASK_FOR_${name}`));
        await refusals[Math.max(index, 0)];
        return Response.json({ error: { message: "bad request from test", type: "invalid_request_error" } }, { status: 400 });
      }
      if (!body.includes('"main_call_0"')) {
        return fakeGatewaySse([
          ...children.map((name, index) => ({
            type: "tool-call",
            toolCallId: `main_call_${index}`,
            toolName: "subagent",
            input: { request: { action: "message", agent: name, message: `HELD_CARD_TASK_FOR_${name}` } },
          })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: "main_done", delta: "HELD_CARD_MAIN_DONE" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    },
    {
      models: [
        { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
        { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
      ],
    },
  );
  session = await startFx(home, stderrPath, gateway, undefined, tracePath, { FX_TRACE_SCOPES: "input,hooks,host" }, workspace);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("HELD_CARD_MAIN_TASK");
  await session.waitForText("HELD_CARD_MAIN_DONE", TIMEOUT);
  await session.sendLiteral("keep my draft");
  await session.waitForText("keep my draft", TIMEOUT);
  releases[0]!();
  const card = await session.waitForPane(
    (pane) => pane.includes(cardOf(children[0]!)) && pane.includes("Change model"),
    TIMEOUT,
  );
  for (const [index, name] of children.entries()) {
    if (index === 0) continue;
    releases[index]!();
    await session.waitForText(`${name} needs you`, TIMEOUT);
  }
  return { card, workspace, tracePath };
}

/** The first line of `name`'s wait card for a refused request. */
function cardOf(name: string): string {
  return `${name}: The provider rejected this request`;
}

const REFUSER_CARD = cardOf("refuser");

/** Picks `openai/gpt-5-mini` in the model picker the card's "Change model" opens, and submits it. */
async function pickModelFromCard(card: string): Promise<void> {
  const option = card.split("\n").map((line) => line.match(/^\s*(?:[▸›>]\s*)?(\d)\.?\s+(.*)$/))
    .find((match) => match?.[2].includes("Change model"));
  if (!option) throw new Error(`no Change model option in:\n${card}`);
  await session!.sendKeys(option[1]);
  await session!.waitForPane((pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"), TIMEOUT);
  await session!.sendLiteral("openai/gpt-5-mini");
  await session!.sendKeys("Enter");
}

tmuxTest(
  "Esc on a subagent's card for a refused request ends its turn with a line that asks nothing, also after a resume",
  async () => {
    const { workspace, tracePath } = await startRefusedCards({}, []);
    await session!.sendKeys("Escape");
    await session!.waitForText("refuser was cancelled", TIMEOUT);

    // The subagent's screen, opened from the agent list: Down opens it on
    // main's row, the next Down selects the subagent, and Enter switches.
    const openRefuser = async (shown: string): Promise<string> => {
      await session!.sendKeys("C-u");
      await session!.waitForPane((pane) => !pane.includes("keep my draft"), TIMEOUT);
      await session!.sendKeys("Down");
      await session!.waitForPane((pane) => pane.includes("esc back") && /[├└] refuser /.test(pane), TIMEOUT);
      await session!.sendKeys("Down");
      await session!.waitForText("enter switch", TIMEOUT);
      await session!.sendKeys("Enter");
      return await session!.waitForPane((text) => text.includes(shown) && !text.includes("esc back"), TIMEOUT);
    };
    // Live, the card's cancel draws no line on the subagent's screen.
    expect(await openRefuser("bad request from test")).not.toContain("What can fx do differently?");

    const rootId = rootSessionIds(home!)[0]!;
    await session!.sendText("/quit");
    await session!.waitForSessionEnd(TIMEOUT);
    session = await startFx(home!, stderrPath!, gateway!, undefined, tracePath, {}, workspace, rootId);
    await session.waitForComposer(TIMEOUT);
    // The resumed screen ends the turn with the saved line, which asks nothing.
    const resumed = await openRefuser("▪ Cancelled");
    expect(resumed.split("\n").map((line) => line.trim()).filter((line) => line.startsWith("▪ Cancelled"))).toEqual(["▪ Cancelled"]);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "[dev-experiment:hooks] a hook that checks a card's model pick keeps the card away until it decides, so Esc twice stops the check and not the subagent",
  async () => {
    const { card, tracePath } = await startRefusedCards(
      { PreModelSwitch: [{ hooks: [{ type: "command", id: "model-holder", command: "sleep 30" }] }] },
      ["model-holder"],
    );
    await pickModelFromCard(card);
    await session!.waitForText("Checking hooks for the model change", TIMEOUT);

    // The request is being answered, not waiting for the person: no card is
    // lent for it, and the keys reach the composer and its draft.
    await session!.sendLiteral("x");
    const held = await session!.waitForPane((pane) => pane.includes("keep my draftx"), TIMEOUT);
    expect(held).toContain("Checking hooks for the model change");
    expect(held).not.toContain(REFUSER_CARD);

    // Esc twice, as the footer says, stops the check, and the subagent stays.
    await session!.sendKeys("Escape");
    await session!.sendKeys("Escape");
    await session!.waitForText("The model change was cancelled", TIMEOUT);
    // The refused request still waits, so its card comes back.
    await session!.waitForText(REFUSER_CARD, TIMEOUT);
    const scrollback = await session!.captureFullScrollback();
    expect(scrollback).not.toContain("refuser was cancelled");
    expect(readFileSync(tracePath, "utf8")).not.toContain("choice=cancel");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "[dev-experiment:hooks] a hook that checks one subagent's card pick lends no other subagent's card beside it, so Esc twice stops the check",
  async () => {
    const { card, workspace, tracePath } = await startRefusedCards(
      (ws) => ({
        PreModelSwitch: [{ hooks: [{ type: "command", id: "model-holder", command: `touch '${join(ws, "hook-started")}'; sleep 30` }] }],
      }),
      ["model-holder"],
      ["alpha", "beta"],
    );
    await pickModelFromCard(card);
    // Main's working line names the subagents it waits on, so the hook's own
    // file shows that the check runs.
    await waitForPath(join(workspace, "hook-started"), TIMEOUT);

    // The held pick stands where alpha's picker stood: beta's card is not lent
    // beside it, the footer names beta, and the keys reach the composer.
    await session!.sendLiteral("x");
    const held = await session!.waitForPane((pane) => pane.includes("keep my draftx"), TIMEOUT);
    expect(held).not.toContain(cardOf("alpha"));
    expect(held).not.toContain(cardOf("beta"));
    expect(held).toContain("beta needs you");

    await session!.sendKeys("Escape");
    await session!.sendKeys("Escape");
    await session!.waitForText("The model change was cancelled", TIMEOUT);
    // Alpha still waits, and its card is the oldest, so it comes back first.
    await session!.waitForText(cardOf("alpha"), TIMEOUT);
    const scrollback = await session!.captureFullScrollback();
    expect(scrollback).not.toContain("beta was cancelled");
    expect(scrollback).not.toContain("alpha was cancelled");
    expect(readFileSync(tracePath, "utf8")).not.toContain("choice=cancel");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "[dev-experiment:hooks] closing a subagent from the agent list while a hook checks its card pick ends the check and lends the next card",
  async () => {
    const { card, workspace } = await startRefusedCards(
      (ws) => ({
        PreModelSwitch: [{ hooks: [{ type: "command", id: "model-holder", command: `echo $$ > '${join(ws, "hook.pid")}'; exec sleep 30` }] }],
      }),
      ["model-holder"],
      ["alpha", "beta"],
    );
    await pickModelFromCard(card);
    const pidFile = join(workspace, "hook.pid");
    const started = Date.now() + TIMEOUT;
    while (!existsSync(pidFile) || readFileSync(pidFile, "utf8").trim() === "") {
      if (Date.now() > started) throw new Error("the PreModelSwitch hook never started");
      await Bun.sleep(25);
    }
    const hookPid = Number(readFileSync(pidFile, "utf8").trim());
    const alive = (pid: number): boolean => {
      try {
        process.kill(pid, 0);
        return true;
      } catch {
        return false;
      }
    };
    expect(alive(hookPid)).toBe(true);
    // Beta's card waits beside the held pick, so the composer has the keys.
    await session!.waitForText("keep my draft", TIMEOUT);
    expect(await session!.capturePane()).not.toContain(cardOf("beta"));

    // Close alpha in the agent list. The list puts a subagent that waits for
    // the person first, so beta's row comes before alpha's: Down opens the
    // list on main's row, two more select alpha, and Delete twice closes it.
    await session!.sendKeys("C-u");
    await session!.waitForPane((pane) => !pane.includes("keep my draft"), TIMEOUT);
    await session!.sendKeys("Down");
    const rowAt = (pane: string, name: string): number => pane.split("\n").findIndex((line) => new RegExp(`[├└] ${name} `).test(line));
    await session!.waitForPane((pane) => pane.includes("esc back") && rowAt(pane, "beta") >= 0 && rowAt(pane, "beta") < rowAt(pane, "alpha"), TIMEOUT);
    await session!.sendKeys("Down");
    await session!.sendKeys("Down");
    await session!.waitForText("enter switch     delete close     esc back", TIMEOUT);
    await session!.sendKeys("DC");
    await session!.waitForText("press delete again to close this subagent", TIMEOUT);
    await session!.sendKeys("DC");
    await session!.waitForPane((pane) => rowAt(pane, "alpha") < 0 && rowAt(pane, "beta") >= 0, TIMEOUT);

    // The close ends alpha's check: its hook stops, and the drop names the close.
    await session!.waitForText("The model change was dropped: its agent closed while its hooks ran.", TIMEOUT);
    const stopBy = Date.now() + 5_000;
    while (alive(hookPid) && Date.now() < stopBy) await Bun.sleep(25);
    expect(alive(hookPid)).toBe(false);
    await session!.sendKeys("Escape");
    // Nothing holds the view now, so beta's card is lent, and beta still waits.
    await session!.waitForText(cardOf("beta"), TIMEOUT);
    const scrollback = await session!.captureFullScrollback();
    expect(scrollback).not.toContain("beta was cancelled");
    expect(scrollback).not.toContain("the session changed while its hooks ran");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "[dev-experiment:hooks] a PostModelSwitch hook's notice shows on main's screen when a card's pick switches the subagent",
  async () => {
    const { card, tracePath } = await startRefusedCards(
      {
        PostModelSwitch: [{
          hooks: [{ type: "command", id: "switch-noter", command: `sleep 0.3; printf '%s' '{"systemMessage":"switch noted"}'` }],
        }],
      },
      ["switch-noter"],
    );
    await pickModelFromCard(card);
    // No PreModelSwitch hook runs, so the switch applies at once.
    await session!.waitForText("refuser continues with openai/gpt-5-mini", TIMEOUT);
    // The switch belongs to the subagent, so its hook's notice shows where the
    // person made it, though another agent is on screen.
    await session!.waitForText("Hook switch-noter: switch noted", 10_000);
    expect(readFileSync(tracePath, "utf8")).not.toContain("dropped the PostModelSwitch result");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "[dev-experiment:hooks] a PostModelSwitch result of a first instance closed while its hook runs is dropped, not shown on the instance left",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-closed-first-switch-"));
    const workspace = join(home, "ws");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(join(workspace, ".fx"), { recursive: true });
    // No session store, so the first instance has no session id and a session
    // check alone cannot tell the two instances apart.
    writeFileSync(join(home, ".fx", "sessions"), "blocked");
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    writeFileSync(
      join(workspace, ".fx", "hooks.json"),
      JSON.stringify({
        hooks: {
          PostModelSwitch: [{
            hooks: [{ type: "command", id: "first-close-post", command: `sleep 1.2; printf '%s' '{"systemMessage":"FIRST_CLOSED_SWITCH"}'` }],
          }],
        },
      }),
    );
    // The person trusts the folder, which turns on its one hook.
    const trusted = await runFx(["hook", "trust", "--json"], { cwd: workspace, env: { HOME: home, AI_AGENT: undefined }, timeoutMs: TIMEOUT });
    expect(trusted.code).toBe(0);
    expect(JSON.parse(trusted.stdout).trusted).toEqual(["first-close-post"]);
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    gateway = startDynamicFakeGateway(
      async () => fakeGatewaySse([
        { type: "text-delta", id: "ok", delta: "OK" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]),
      {
        models: [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
        ],
      },
    );
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, { FX_TRACE_SCOPES: "hooks,host" }, workspace, undefined, ["--instances", "2"]);
    await session.waitForText("fx 1/2", TIMEOUT);
    await session.sendText("/model openai/gpt-5-mini");
    await session.waitForText("Running the model switch hooks", TIMEOUT);
    // The first instance closes while its PostModelSwitch hook still runs.
    await session.sendText("/close");
    await session.waitForPane((pane) => !pane.includes("fx 1/2"), TIMEOUT);

    // The result belongs to the closed instance, so it is dropped with a
    // trace and never shown on the instance that is left.
    const deadline = Date.now() + TIMEOUT;
    while (!readFileSync(tracePath, "utf8").includes("dropped the PostModelSwitch result")) {
      if (Date.now() > deadline) throw new Error("the PostModelSwitch result was not dropped");
      await Bun.sleep(25);
    }
    await Bun.sleep(1_500);
    expect(await session.captureFullScrollback()).not.toContain("FIRST_CLOSED_SWITCH");
  },
  60_000,
);

tmuxTest(
  "a rejected Grok refresh retires the session without using Gateway credentials",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-grok-rejected-refresh-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth({ rejectRefresh: true });
    writeSeededGrokLogin(home, grok.initialAccessToken, "acct_grok_e2e", Date.now() - 60_000);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
      { mode: 0o600 },
    );

    try {
      session = await startFx(
        home,
        stderrPath,
        gateway,
        undefined,
        undefined,
        { ...grok.env, FX_MODEL: undefined },
      );
      await session.waitForComposer(TIMEOUT);
      await session.sendText("retire the rejected Grok login");
      await session.waitForPane(
        (pane) =>
          pane.includes("Grok subscription sign-in expired.") &&
          pane.includes("press enter to sign in again."),
        TIMEOUT,
      );

      expect(grok.requests.filter(
        (request) => request.path === "/oauth2/token" && request.body?.includes("grant_type=refresh_token"),
      )).toHaveLength(1);
      expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(false);
      expect(gateway.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

test("Codex refresh save failure keeps the saved login and says it could not be saved", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-chatgpt-refresh-save-failure-"));
  gateway = startFakeGateway([]);
  const authPath = join(home, ".fx", "chatgpt-auth.json");
  chatgptOauth = startFakeChatGptOAuth({
    beforeRefreshResponse() {
      chmodSync(authPath, 0o400);
    },
  });
  writeSeededChatGptLogin(home, chatgptOauth.accessToken, Date.now() - 60_000);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
    { mode: 0o600 },
  );

  const result = await runFx(["ask", "--json", "--no-save", "do not use another credential"], {
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      ...chatgptOauth.env,
    },
    timeoutMs: TIMEOUT,
  });

  expect(
    result.code,
    `signal: ${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`,
  ).toBe(1);
  expect(JSON.parse(result.stdout).error).toBe("CredentialRefreshPersistenceUncertain");
  // The read-only file refused the refreshed login and the kept one with the
  // rotated token, so the saved login is as it was.
  const saved = JSON.parse(readFileSync(authPath, "utf8"));
  expect(saved.refresh_token).toBe("chatgpt-refresh");
  expect(saved.access_token).toBe(chatgptOauth.accessToken);
  expect(gateway.requests).toHaveLength(0);
});

test("Grok refresh save failure keeps the saved login and says it could not be saved", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-refresh-save-failure-"));
  gateway = startFakeGateway([]);
  const authPath = join(home, ".fx", "grok-auth.json");
  const grok = startFakeGrokOAuth({
    beforeRefreshResponse() {
      chmodSync(authPath, 0o400);
    },
  });
  writeSeededGrokLogin(home, grok.initialAccessToken, "acct_grok_e2e", Date.now() - 60_000);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
    { mode: 0o600 },
  );

  try {
    const result = await runFx(["ask", "--json", "--no-save", "do not use another credential"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        ...grok.env,
      },
      timeoutMs: TIMEOUT,
    });

    expect(
      result.code,
      `signal: ${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`,
    ).toBe(1);
    expect(JSON.parse(result.stdout).error).toBe("CredentialRefreshPersistenceUncertain");
    // The read-only file refused the refreshed login and the kept one with the
    // rotated token, so the saved login is as it was.
    const saved = JSON.parse(readFileSync(authPath, "utf8"));
    expect(saved.refresh_token).toBe("grok-refresh");
    expect(saved.access_token).toBe(grok.initialAccessToken);
    expect(gateway.requests).toHaveLength(0);
  } finally {
    grok.stop();
  }
});

tmuxTest(
  "provider picker walks every column and Left steps back",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-setup-hub-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, 1, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.resizeWindow(100, 36);
    await session.sendText("/provider");
    const root = await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    expect(root).toContain("vercel · current");
    expect(root).not.toContain("Connections");

    // Right acts as Enter on the highlighted row: into the method column.
    await session.sendKeys("Right");
    const methods = await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    expect(methods).toContain("api-key · current");

    // oauth with a live session opens the team column; the env key is doing
    // inference, so no team is marked current.
    await session.sendKeys("Right");
    const teams = await session.waitForText("vercel-labs", TIMEOUT);
    expect(teams).not.toContain("vercel-labs · current");

    // Left reopens the previous column with the old choice highlighted.
    await session.sendKeys("Left");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );

    await session.sendKeys("Down");
    await session.sendKeys("Right");
    const keySources = await session.waitForPane(
      (pane) => pane.includes("env · AI_GATEWAY_API_KEY · current") && pane.includes("new · paste a key"),
      TIMEOUT,
    );
    expect(keySources).not.toContain("saved · saved by fx");

    await session.sendKeys("Down");
    await session.sendKeys("Right");
    const keyField = await session.waitForText("Paste or type a key", TIMEOUT);
    expect(keyField).toContain("enter saves");
    await session.sendKeys("Escape");
    await session.waitForComposer(TIMEOUT);

    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "provider picker shows the column its text names after Backspace and Ctrl+W",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-provider-columns-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.resizeWindow(100, 36);
    const composerLine = (pane: string) => pane.split("\n").find((line) => line.startsWith("┃ /provider"))?.trimEnd();
    const openTeamColumn = async () => {
      await session!.sendText("/provider");
      await session!.waitForPane((pane) => pane.includes("codex"), TIMEOUT);
      await session!.sendKeys("Right");
      await session!.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await session!.sendKeys("Right");
      await session!.waitForPane((pane) => composerLine(pane) === "┃ /provider vercel oauth" && pane.includes("vercel-labs"), TIMEOUT);
    };

    // Erasing into `oauth` shows the method column filtered by what is left.
    await openTeamColumn();
    await session.sendKeys("BSpace");
    await session.sendKeys("BSpace");
    const erased = await session.waitForPane((pane) => composerLine(pane) === "┃ /provider vercel oaut" && !pane.includes("vercel-labs"), TIMEOUT);
    expect(erased).not.toContain("No matching providers");
    expect(erased).toContain("oauth");
    expect(erased).not.toContain("api-key");
    // Enter there takes the row it shows, back into the team column.
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => composerLine(pane) === "┃ /provider vercel oauth" && pane.includes("vercel-labs"), TIMEOUT);

    // Ctrl+W erases the method word, so the text names only the provider.
    await session.sendKeys("C-w");
    const methods = await session.waitForPane((pane) => composerLine(pane) === "┃ /provider vercel" && !pane.includes("vercel-labs"), TIMEOUT);
    expect(methods).toContain("oauth");
    expect(methods).toContain("api-key");
    expect(methods).not.toContain("vercel · current");

    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "first-run Vercel team Escape continues into the setup hub",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-onboarding-team-back-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      {
        teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
      },
    );

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_SKIP_ONBOARDING: "0",
    });
    await session.waitForText("Welcome to fx", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.sendKeys("Escape");
    const setup = await session.waitForPane(
      (pane) => pane.includes("Setup") && /Connections\s+connected/.test(pane),
      TIMEOUT,
    );
    expect(setup).toMatch(/^› Vercel team\s+choose a team$/m);
    expect(setup).not.toContain("Welcome to fx");
    expect(setup).not.toContain("sign in to manage");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

for (const [provider, help] of [
  ["gateway", "fx needs access to Vercel AI Gateway."],
  ["codex", "Codex needs a subscription login."],
  ["grok", "Grok needs a subscription login."],
] as const) {
  tmuxTest(`/status keeps ${provider} authentication requirements without credentials`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-status-provider-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    mkdirSync(join(home, ".fx"));
    const settingsPath = join(home, ".fx", "settings.json");
    const settings = JSON.stringify({ provider, models: { [provider]: "test-model" } });
    writeFileSync(settingsPath, settings);
    gateway = startFakeGateway([]);
    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/status");
    const panel = await waitForStatusPanel(session, TIMEOUT, (shown) => shown.fields["Auth help"] !== undefined);
    expect(await session.captureFullScrollbackEscapes()).toContain(help);
    await closeStatusPanel(session, TIMEOUT);
    expect(panel.fields["Auth help"]).toStartWith(help);
    if (provider !== "gateway") {
      expect(panel.fields.Provider).toBe(`${provider === "codex" ? "Codex" : "Grok"} subscription`);
      expect(panel.fields["Auth help"]).not.toContain("fx needs access to Vercel AI Gateway");
    }
    // Missing, and not refreshable.
    expect(panel.fields.Auth).toBe("missing");
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(settingsPath, "utf8")).toBe(settings);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);
}

for (const [source, help] of [
  ["vercel_oidc_token", "VERCEL_OIDC_TOKEN is selected but unavailable."],
  ["stored_key", "A stored API key is selected but unavailable."],
] as const) {
  tmuxTest(`/status retains ${source} until another credential is selected`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-status-explicit-key-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    mkdirSync(join(home, ".fx"));
    const settingsPath = join(home, ".fx", "settings.json");
    const settings = JSON.stringify({ provider: "gateway", credential_source: source });
    writeFileSync(settingsPath, settings);
    gateway = startFakeGateway([fakeGatewayFinalText("EXPLICIT_KEY_RECOVERED")]);
    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);
    const missing = await readStatusPanel(session, TIMEOUT, (panel) => panel.fields["Auth help"] !== undefined);
    expect(missing.fields["Auth help"]).toStartWith(help);
    expect(missing.fields["Auth help"]).not.toContain("set AI_GATEWAY_API_KEY");
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(settingsPath, "utf8")).toBe(settings);

    await selectEnvKeyCredential(session);
    await session.sendText("Verify the account with a greeting.");
    await session.waitForText("EXPLICIT_KEY_RECOVERED", TIMEOUT);
    const recovered = await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    expect(recovered.labels).not.toContain("Auth help");
    expect(JSON.parse(readFileSync(settingsPath, "utf8")).credential_source).toBe("ai_gateway_api_key");
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);
}

tmuxTest("/status preserves a missing selected login through explicit key recovery", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-status-selected-login-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  mkdirSync(join(home, ".fx"));
  const settingsPath = join(home, ".fx", "settings.json");
  const settings = JSON.stringify({
    provider: "gateway",
    models: { gateway: FAKE_GATEWAY_MODEL },
    credential_source: "fx_login",
  });
  writeFileSync(settingsPath, settings);
  gateway = startFakeGateway([fakeGatewayFinalText("SELECTED_KEY_RECOVERED")]);
  session = await startFx(home, stderrPath, gateway);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/status");
  const missing = await waitForStatusPanel(session, TIMEOUT, (panel) => panel.fields["Auth help"] !== undefined);
  expect(await session.captureFullScrollbackEscapes()).toContain("fx login is selected but unavailable.");
  await closeStatusPanel(session, TIMEOUT);
  expect(missing.fields["Auth help"]).toStartWith("fx login is selected but unavailable.");
  expect(missing.fields["Auth help"]).toContain("Run /login to reconnect");
  expect(missing.fields["Auth help"]).not.toContain("or set AI_GATEWAY_API_KEY");
  expect(gateway.requests).toHaveLength(0);
  expect(readFileSync(settingsPath, "utf8")).toBe(settings);

  writeFileSync(settingsPath, "{broken");
  // Unreadable settings leave the selected credential unknown, so the panel
  // says so and shows no auth.
  const unreadable = await readStatusPanel(session, TIMEOUT, (panel) => panel.fields.Settings !== undefined);
  expect(unreadable.fields.Settings).toStartWith("couldn't be read: ");
  expect(unreadable.labels).not.toContain("Auth");
  expect(unreadable.labels).not.toContain("Auth help");
  expect(gateway.requests).toHaveLength(0);
  writeFileSync(settingsPath, settings);

  await selectEnvKeyCredential(session);
  await session.sendText("Verify the selected account with a greeting.");
  await session.waitForText("SELECTED_KEY_RECOVERED", TIMEOUT);
  expect(JSON.parse(readFileSync(settingsPath, "utf8")).credential_source).toBe("ai_gateway_api_key");
  writeFileSync(settingsPath, "{broken");
  const recovered = await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
  expect(recovered.labels).not.toContain("Auth help");
  expect(recovered.labels).not.toContain("Settings");
  expect(readFileSync(settingsPath, "utf8")).toBe("{broken");
  expect(gateway.requests).toHaveLength(1);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, TIMEOUT);

for (const provider of ["codex", "grok"] as const) {
  tmuxTest(`/status retains ${provider} storage failure after unrelated logout`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-status-logout-storage-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    if (provider === "codex") writeSeededChatGptLogin(home);
    else writeSeededGrokLogin(home, "unreadable-grok-token");
    const credentialPath = join(home, ".fx", provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json");
    linkSync(credentialPath, join(home, "credential.alias"));
    const settingsPath = join(home, ".fx", "settings.json");
    const settings = JSON.stringify({ provider, models: { [provider]: "test-model" } });
    writeFileSync(settingsPath, settings);
    gateway = startFakeGateway([]);
    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout vercel");
    await session.waitForText("No fx login session found.", TIMEOUT);
    const unavailable = await readStatusPanel(session, TIMEOUT, (panel) => panel.fields["Auth help"] !== undefined);
    expect(unavailable.fields["Auth help"]).toContain("Saved credential storage is unavailable");
    expect(existsSync(credentialPath)).toBe(true);
    expect(readFileSync(settingsPath, "utf8")).toBe(settings);
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);
}

async function startFxWithoutAuth(
  testHome: string,
  testStderrPath: string,
  fakeGateway: ReturnType<typeof startFakeGateway>,
  cwd?: string,
): Promise<TmuxSession> {
  return TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd,
    env: {
      HOME: testHome,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_OAUTH_CLIENT_ID: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_GATEWAY_BASE_URL: fakeGateway.baseUrl,
      FX_GATEWAY_CHAT_URL: fakeGateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${fakeGateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
    },
    stderrPath: testStderrPath,
    width: 100,
    height: 30,
  });
}

async function waitForModelRequestCount(
  fakeGateway: ReturnType<typeof startFakeGateway>,
  count: number,
): Promise<void> {
  const started = Date.now();
  while (fakeGateway.modelRequests.length < count) {
    if (Date.now() - started >= TIMEOUT) {
      throw new Error(
        `Timed out waiting for ${count} model requests; saw ${fakeGateway.modelRequests.length}`,
      );
    }
    await Bun.sleep(25);
  }
}

async function waitForOAuthRequestCount(
  fakeOAuth: ReturnType<typeof startFakeOAuth>,
  count: number,
): Promise<void> {
  const started = Date.now();
  while (fakeOAuth.requests.length < count) {
    if (Date.now() - started >= TIMEOUT) {
      throw new Error(
        `Timed out waiting for ${count} OAuth requests; saw ${fakeOAuth.requests.length}`,
      );
    }
    await Bun.sleep(25);
  }
}

async function waitForTrace(
  tracePath: string,
  needle: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    if (existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(needle)) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for trace: ${needle}`);
}

async function enterSwitchCredential(pickerSession: TmuxSession): Promise<void> {
  await pickerSession.sendKeys("Up");
  await pickerSession.sendKeys("Enter");
  await pickerSession.waitForPane(
    (pane) => pane.includes("Credential source") && pane.includes("Automatic"),
    TIMEOUT,
  );
}

/** A loopback URL whose port refuses connections: a server takes a free port
 * and closes it again. */
async function refusedLoopbackUrl(path: string): Promise<string> {
  const server = createServer();
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  await new Promise<void>(resolve => server.close(() => resolve()));
  return `http://127.0.0.1:${port}${path}`;
}

/** Screen text with wrapping and indentation collapsed to single spaces. */
function collapsedText(text: string): string {
  return text.replace(/\s+/g, " ");
}

/** How many times `text` shows in the session's whole scrollback. A failed
 * capture reads as empty, which would count 0 and let a later wait take an
 * old line for a new one, so it fails the test instead. */
async function scrollbackCount(target: TmuxSession, text: string): Promise<number> {
  const scrollback = await target.captureFullScrollback();
  if (scrollback === "") throw new Error(`could not read the scrollback to count ${JSON.stringify(text)}`);
  return scrollback.split(text).length - 1;
}

/** Waits until `text` shows more than `seen` times in the scrollback. Count
 * `seen` before the action that writes `text` again: a line an earlier action
 * left on screen would satisfy `waitForText` before fx runs this one. */
async function waitForNewScrollbackText(target: TmuxSession, text: string, seen: number): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while ((await scrollbackCount(target, text)) <= seen) {
    if (Date.now() > deadline) {
      throw new Error(`Timed out waiting for another ${JSON.stringify(text)} after ${seen}:\n${await target.capturePane()}`);
    }
    await Bun.sleep(25);
  }
}

async function openProviderPicker(pickerSession: TmuxSession): Promise<void> {
  await pickerSession.sendText("/provider");
  await pickerSession.waitForPane(
    (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
    TIMEOUT,
  );
}

// The inline picker replaced the hub's Credential source screen. Selecting the
// fx login now goes through the oauth method; with no teams to refine it, the
// choice commits the credential directly.
async function selectFxLoginCredential(pickerSession: TmuxSession): Promise<void> {
  await openProviderPicker(pickerSession);
  await pickerSession.sendKeys("Enter");
  await pickerSession.waitForPane(
    (pane) => pane.includes("oauth") && pane.includes("api-key"),
    TIMEOUT,
  );
  await pickerSession.sendKeys("Enter");
  const outcome = await pickerSession.waitForPane(
    (pane) => pane.includes("Switched credential to fx login") || pane.includes("vercel-labs"),
    TIMEOUT,
  );
  if (!outcome.includes("Switched credential to fx login")) {
    await pickerSession.sendKeys("Enter");
    await pickerSession.waitForText("Changed Vercel team", TIMEOUT);
  }
}

// Selecting the environment key goes through the api-key method's which-key
// column, which lists it as `env`.
async function selectEnvKeyCredential(pickerSession: TmuxSession): Promise<void> {
  await openProviderPicker(pickerSession);
  await pickerSession.sendKeys("Enter");
  await pickerSession.waitForPane(
    (pane) => pane.includes("oauth") && pane.includes("api-key"),
    TIMEOUT,
  );
  await pickerSession.sendKeys("Down");
  await pickerSession.sendKeys("Enter");
  await pickerSession.waitForPane(
    (pane) => pane.includes("env · AI_GATEWAY_API_KEY") && pane.includes("new · paste a key"),
    TIMEOUT,
  );
  await pickerSession.sendKeys("Enter");
  await pickerSession.waitForText("Switched credential to AI_GATEWAY_API_KEY", TIMEOUT);
}

function savedCredentialSource(testHome: string): string | undefined {
  const settingsPath = join(testHome, ".fx", "settings.json");
  if (!existsSync(settingsPath)) return undefined;
  return (JSON.parse(readFileSync(settingsPath, "utf8")) as { credential_source?: string })
    .credential_source;
}

profileStoredKeyTmuxTest(
  "stored-key setup persists ahead of the environment",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stored-key-preference-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(STORED_RESPONSE)]);

    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      FX_DISABLE_KEYCHAIN: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");

    // Typing the full path exercises both space-advance columns: the space
    // after "vercel" opens the methods, the space after "api-key" opens the
    // which-key column, and Enter on "new" opens the masked field.
    await session.sendText("/provider vercel api-key new");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText(STORED_TOKEN);
    await session.sendKeys("Enter");
    await session.waitForText("Saved the API key to profile file and made it active", TIMEOUT);
    await session.sendText("/provider vercel api-key");
    const keyColumn = await session.waitForPane(
      (pane) => pane.includes("saved · saved by fx · current"),
      TIMEOUT,
    );
    expect(keyColumn).toContain("env   · AI_GATEWAY_API_KEY");
    await session.sendKeys("Escape");
    await session.sendKeys("C-u");
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "stored API key (profile file)");
    expect(savedCredentialSource(home)).toBe("stored_key");

    const keyPath = join(home, ".fx", "api-key");
    expect(readFileSync(keyPath, "utf8")).toBe(STORED_TOKEN);
    expect(statSync(keyPath).mode & 0o777).toBe(0o600);

    await session.kill();
    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      FX_DISABLE_KEYCHAIN: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "stored API key (profile file)");
    await session.sendText("use the stored key after restart");
    await session.waitForText(STORED_RESPONSE, TIMEOUT);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${STORED_TOKEN}`);

    const output = await session.captureFullScrollback();
    expect(output).not.toContain(STORED_TOKEN);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "stored-key setup saves to profile file and persists when FX_DISABLE_KEYCHAIN=1",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stored-key-disable-kc-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const sentinel = "fxsentinel-k1-tui-e2e-key";
    gateway = startFakeGateway([fakeGatewayFinalText(STORED_RESPONSE)]);

    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      FX_DISABLE_KEYCHAIN: "1",
    });
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");

    await session.sendText("/provider vercel api-key new");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText(sentinel);
    await session.sendKeys("Enter");
    await session.waitForText("Saved the API key to profile file and made it active", TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "stored API key (profile file)");
    expect(savedCredentialSource(home)).toBe("stored_key");

    const keyPath = join(home, ".fx", "api-key");
    expect(readFileSync(keyPath, "utf8")).toBe(sentinel);
    expect(statSync(keyPath).mode & 0o777).toBe(0o600);

    await session.kill();
    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      FX_DISABLE_KEYCHAIN: "1",
    });
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "stored API key (profile file)");
    await session.sendText("use the stored key with keychain disabled");
    await session.waitForText(STORED_RESPONSE, TIMEOUT);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${sentinel}`);

    const output = await session.captureFullScrollback();
    expect(output).not.toContain(sentinel);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "the API key check reads a model list past the credits cap up to the catalog's 16 MiB and refuses a larger one",
  async () => {
    // The key check reads the whole catalog at FX_GATEWAY_BASE_URL's
    // /coding-agent/v1/models, so it keeps the catalog reader's 16 MiB cap,
    // not the 1 MiB of a credits answer.
    const mib = 1024 * 1024;
    const key = "fxsentinel-key-check-cap";
    let size = 0;
    const keyChecks: Array<string | null> = [];
    const keyServer = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        if (new URL(request.url).pathname !== "/coding-agent/v1/models") return new Response("{}", { status: 404 });
        keyChecks.push(request.headers.get("authorization"));
        const head = '{"object":"list","data":[],"pad":"';
        const tail = '"}';
        return new Response(head + "x".repeat(size - head.length - tail.length) + tail, {
          headers: { "content-type": "application/json" },
        });
      },
    });
    try {
      for (const [bytes, notice] of [
        [2 * mib, "Saved the API key to profile file and made it active"],
        [17 * mib, "Could not verify that API key with AI Gateway. Nothing was stored."],
      ] as const) {
        size = bytes;
        home = mkdtempSync(join(tmpdir(), "fx-tui-key-check-cap-"));
        stderrPath = join(home, "stderr.log");
        writeFileSync(stderrPath, "");
        const tracePath = join(home, "trace.log");
        gateway = startFakeGateway([]);
        session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
          FX_GATEWAY_BASE_URL: `http://127.0.0.1:${keyServer.port}`,
        });
        await session.waitForComposer(TIMEOUT);
        const checksBefore = keyChecks.length;

        await session.sendText("/provider vercel api-key new");
        await session.waitForText("Paste or type a key", TIMEOUT);
        await session.sendLiteralText(key);
        await session.sendKeys("Enter");
        await session.waitForText(notice, TIMEOUT);

        expect(keyChecks.slice(checksBefore)).toEqual([`Bearer ${key}`]);
        if (bytes > 16 * mib) {
          expect(readFileSync(tracePath, "utf8")).toContain("api key validation failed err=GatewayJsonResponseTooLarge");
          expect(existsSync(join(home, ".fx", "api-key"))).toBe(false);
        } else {
          expect(readFileSync(join(home, ".fx", "api-key"), "utf8")).toBe(key);
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        await session.kill();
        session = null;
        gateway.stop();
        gateway = null;
        rmSync(home, { recursive: true, force: true });
        home = null;
      }
    } finally {
      keyServer.stop(true);
    }
  },
  90_000,
);

tmuxTest(
  "the API key check names a connection AI Gateway refused and stores nothing",
  async () => {
    // A port nothing listens on: a server that ended gave it back.
    const closed = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") });
    const closedPort = closed.port;
    closed.stop(true);
    home = mkdtempSync(join(tmpdir(), "fx-tui-key-check-refused-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    gateway = startFakeGateway([]);
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
      FX_GATEWAY_BASE_URL: `http://127.0.0.1:${closedPort}`,
    });
    await session.waitForComposer(TIMEOUT);

    await session.sendText("/provider vercel api-key new");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText("fxsentinel-key-check-refused");
    await session.sendKeys("Enter");
    await session.waitForText(
      "Could not verify that API key with AI Gateway: connection refused. Nothing was stored.",
      TIMEOUT,
    );

    expect(readFileSync(tracePath, "utf8")).toContain("api key validation failed err=ConnectionRefused");
    expect(existsSync(join(home, ".fx", "api-key"))).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

/** A model-list request that waits, once armed, until the test releases it. */
type HeldModels = { armed: boolean; started: boolean; release: () => void; held: Promise<void> };

function heldModels(armed: boolean): HeldModels {
  let release!: () => void;
  const held = new Promise<void>((resolve) => {
    release = resolve;
  });
  return { armed, started: false, release, held };
}

const STALE_SAVE_KEY = "fxsentinel-stale-switch-key";
const STALE_SAVED_ONLY = "Saved the API key to profile file. Your later choice stays in use.";

type StaleKeySaveOptions = {
  /** Profile settings beside the connection and models, such as a saved credential choice. */
  settings?: Record<string, unknown>;
  issuerUrl?: string;
  /** Runs once the servers and settings exist, before fx starts, with the environment `fx ask` needs. */
  beforeStart?: (env: Record<string, string | undefined>) => Promise<void>;
  /** Runs on the started fx before the key is entered. */
  beforeSave?: () => Promise<void>;
};

/**
 * fx on `provider` with a local connection beside the fake gateway, whose
 * model list waits for each armed hold by the key it is sent with: the new
 * key's check (armed) and the environment key's (armed by the test).
 */
async function startStaleKeySave(testHome: string, provider: "gateway" | "local", options: StaleKeySaveOptions = {}) {
  const localModels: string[] = [];
  const local = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const body = (await request.json()) as { model: string };
      localModels.push(body.model);
      return completion(body.model, "LOCAL_PROVIDER_REPLY");
    },
  });
  const holds: Record<string, HeldModels> = {
    [`Bearer ${STALE_SAVE_KEY}`]: heldModels(true),
    [`Bearer ${ENV_TOKEN}`]: heldModels(false),
  };
  const stop = () => {
    for (const hold of Object.values(holds)) hold.release();
    local.stop(true);
  };
  try {
    gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_REPLY")], {
      models: async (request) => {
        const hold = holds[request.headers.get("authorization") ?? ""];
        if (hold?.armed) {
          hold.started = true;
          await hold.held;
        }
        return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
      },
    });
    mkdirSync(join(testHome, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(join(testHome, ".fx", "settings.json"), JSON.stringify({
      session_titles: false,
      provider,
      providers: {
        local: {
          protocol: "openai-chat-completions",
          base_url: `http://127.0.0.1:${local.port}/v1`,
          auth: { type: "none" },
          model_metadata: { "local-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } },
        },
      },
      models: { gateway: FAKE_GATEWAY_MODEL, local: "local-model" },
      ...options.settings,
    }), { mode: 0o600 });
    await options.beforeStart?.({
      HOME: testHome,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      FX_DISABLE_KEYCHAIN: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: undefined,
    });
    session = await startFx(testHome, stderrPath!, gateway, options.issuerUrl, undefined, { FX_MODEL: undefined });
    await session.waitForComposer(TIMEOUT);
    await options.beforeSave?.();

    // The inline field asks the save to switch to the gateway; its check waits.
    await session.sendText("/provider vercel api-key new");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText(STALE_SAVE_KEY);
    await session.sendKeys("Enter");
    await session.waitForPane(() => holds[`Bearer ${STALE_SAVE_KEY}`].started, TIMEOUT);
    await session.sendKeys("C-u");
  } catch (err) {
    stop();
    throw err;
  }
  return {
    local,
    localModels,
    saveCheck: holds[`Bearer ${STALE_SAVE_KEY}`],
    envModels: holds[`Bearer ${ENV_TOKEN}`],
    stop,
  };
}

async function expectStaleSaveLeftNoTrace(testHome: string): Promise<void> {
  const output = await session!.captureFullScrollback();
  expect(output).not.toContain(STALE_SAVE_KEY);
  expect(output).toContain(STALE_SAVED_ONLY);
  expect(output).not.toContain("made it active");
  expect(savedCredentialSource(testHome)).not.toBe("stored_key");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}

// The inline key field asks the save to switch to the gateway, but a choice
// the person makes while the save still runs is the newer one: the save only
// stores the key, and that choice keeps its provider, credential, and any
// switch it started (RULES H7).
tmuxTest(
  "an inline key save that lands after a local provider pick keeps the local provider and sends nothing to the gateway",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-switch-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fixture = await startStaleKeySave(home, "gateway");
    try {
      await session!.sendText("/provider local");
      await session!.waitForText("Switched to local", TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      await session!.sendText("which provider answers");
      const answered = await session!.waitForPane(
        (pane) => pane.includes("LOCAL_PROVIDER_REPLY") || pane.includes("GATEWAY_REPLY"),
        TIMEOUT,
      );
      expect(answered).toContain("LOCAL_PROVIDER_REPLY");
      expect(fixture.localModels).toEqual(["local-model"]);
      expect(gateway!.requests).toHaveLength(0);
      await expectStaleSaveLeftNoTrace(home);
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

tmuxTest(
  "an inline key save that lands after an environment key pick on the gateway keeps that key",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-source-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fixture = await startStaleKeySave(home, "gateway");
    try {
      // Already on the gateway, so this pick switches no provider.
      await session!.sendText("/provider vercel api-key env");
      await session!.waitForText("Switched credential to AI_GATEWAY_API_KEY", TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      await session!.sendText("which key answers");
      await session!.waitForText("GATEWAY_REPLY", TIMEOUT);
      expect(gateway!.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
      expect(savedCredentialSource(home)).toBe("ai_gateway_api_key");
      await expectStaleSaveLeftNoTrace(home);
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

tmuxTest(
  "an inline key save that lands while a newer switch to the gateway prepares lets that switch finish",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-preparation-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fixture = await startStaleKeySave(home, "local");
    try {
      // The environment key's switch from local waits on its model list.
      fixture.envModels.armed = true;
      await session!.sendText("/provider vercel api-key env");
      await session!.waitForPane(() => fixture.envModels.started, TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      fixture.envModels.release();
      const switched = await session!.waitForPane(
        (pane) => pane.includes("Switched to Vercel AI Gateway") || pane.includes("Provider preparation cancelled"),
        TIMEOUT,
      );
      expect(switched).toContain("Switched to Vercel AI Gateway");
      await session!.sendText("which provider answers");
      await session!.waitForText("GATEWAY_REPLY", TIMEOUT);
      expect(gateway!.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
      expect(fixture.localModels).toEqual([]);
      await expectStaleSaveLeftNoTrace(home);
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

tmuxTest(
  "an inline key save that lands after /logout keeps the key fx falls back to",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-logout-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    oauth = startFakeOAuth("unused-token");
    writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
    const fixture = await startStaleKeySave(home, "gateway", {
      settings: { credential_source: "fx_login" },
      issuerUrl: oauth.issuerUrl,
    });
    try {
      // The sign-out changes the credential the gateway gets; it is no
      // provider pick.
      await session!.sendText("/logout");
      await session!.waitForText("Signed out of fx.", TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      await session!.sendText("which key answers");
      await session!.waitForText("GATEWAY_REPLY", TIMEOUT);
      expect(gateway!.requests[0].headers.get("authorization")).not.toBe(`Bearer ${STALE_SAVE_KEY}`);
      await expectStaleSaveLeftNoTrace(home);
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

tmuxTest(
  "an inline key save that lands after a resume of another local session keeps that session local",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-same-resume-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fixture = await startStaleKeySave(home, "local", {
      // Another session on the same local connection, so the resume leaves
      // the provider and the credential as they were.
      beforeStart: async (env) => {
        const seeded = await runFx(["ask", "--provider", "local", "seed local session"], { env, timeoutMs: 20_000 });
        if (seeded.code !== 0) throw new Error(seeded.stdout + seeded.stderr);
      },
      // A turn first, so the local credential is chosen before the save.
      beforeSave: async () => {
        await session!.sendText("first local turn");
        await session!.waitForReplyAndTurnEnd("LOCAL_PROVIDER_REPLY", TIMEOUT);
      },
    });
    try {
      await session!.sendText("/resume");
      await session!.waitForPane((pane) => pane.includes("enter resume") && pane.includes("seed local session"), TIMEOUT);
      await session!.sendKeys("Enter");
      await session!.waitForText("session resumed", TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      // The resumed history already shows a local reply, so wait on requests.
      await session!.sendText("which provider answers");
      await session!.waitForPane(() => fixture.localModels.length > 2 || gateway!.requests.length > 0, TIMEOUT);
      expect(fixture.localModels).toEqual(["local-model", "local-model", "local-model"]);
      expect(gateway!.requests).toHaveLength(0);
      await expectStaleSaveLeftNoTrace(home);
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

tmuxTest(
  "an inline key save that lands after a second instance resumes a local session keeps the local provider",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-resume-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fixture = await startStaleKeySave(home, "gateway", {
      // A session saved on the local connection for the second instance to resume.
      beforeStart: async (env) => {
        const seeded = await runFx(["ask", "--provider", "local", "seed local session"], { env, timeoutMs: 20_000 });
        if (seeded.code !== 0) throw new Error(seeded.stdout + seeded.stderr);
      },
      beforeSave: async () => {
        await session!.sendText("/launch");
        await session!.waitForPane((pane) => pane.includes("fx 2"), TIMEOUT);
      },
    });
    try {
      // The resume moves the second instance to the session's provider; it
      // is no provider pick.
      await session!.sendText("/resume");
      await session!.waitForPane((pane) => pane.includes("enter resume") && pane.includes("seed local session"), TIMEOUT);
      await session!.sendKeys("Enter");
      await session!.waitForText("session resumed", TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      // The resumed history already shows a local reply, so wait on requests.
      await session!.sendText("which provider answers");
      await session!.waitForPane(() => fixture.localModels.length > 1 || gateway!.requests.length > 0, TIMEOUT);
      expect(fixture.localModels).toEqual(["local-model", "local-model"]);
      expect(gateway!.requests).toHaveLength(0);
      await expectStaleSaveLeftNoTrace(home);
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

// A sign-out that leaves the credential fx uses as it was is still the
// person's choice: the save only stores its key (RULES H7).
for (const signedOut of ["on a local provider", "on the gateway's environment key"] as const) {
  tmuxTest(
    `an inline key save that lands after /logout ${signedOut} keeps the provider and credential in use`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-logout-kept-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      oauth = startFakeOAuth("unused-token");
      writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_fixture");
      const local = signedOut === "on a local provider";
      const fixture = await startStaleKeySave(home, local ? "local" : "gateway", {
        settings: local ? {} : { credential_source: "ai_gateway_api_key" },
        issuerUrl: oauth.issuerUrl,
        // A turn first, so the credential in use is chosen before the save.
        beforeSave: async () => {
          await session!.sendText("first turn");
          await session!.waitForReplyAndTurnEnd(local ? "LOCAL_PROVIDER_REPLY" : "GATEWAY_REPLY", TIMEOUT);
        },
      });
      try {
        const asked = local ? fixture.localModels.length : gateway!.requests.length;
        await session!.sendText("/logout");
        await session!.waitForText("Signed out", TIMEOUT);

        fixture.saveCheck.release();
        await session!.waitForText("Saved the API key to profile file", TIMEOUT);
        await session!.sendText("which provider answers");
        if (local) {
          await session!.waitForPane(() => fixture.localModels.length > asked || gateway!.requests.length > 0, TIMEOUT);
          expect(fixture.localModels).toEqual(["local-model", "local-model"]);
          expect(gateway!.requests).toHaveLength(0);
        } else {
          await session!.waitForPane(() => gateway!.requests.length > asked, TIMEOUT);
          expect(gateway!.requests.at(-1)!.headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
        }
        await expectStaleSaveLeftNoTrace(home);
      } finally {
        fixture.stop();
      }
    },
    60_000,
  );
}

// The resume picker opens a session on its worker and may first ask where
// to work; the choice counts from the pick, not from when the session opens.
tmuxTest(
  "an inline key save that lands while a picked session from another folder waits on the folder question only stores the key",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-stale-key-folder-resume-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const otherFolder = mkdtempSync(join(home, "other-folder-"));
    const fixture = await startStaleKeySave(home, "local", {
      beforeStart: async (env) => {
        const seeded = await runFx(["ask", "--provider", "local", "seed folder session"], { env, cwd: otherFolder, timeoutMs: 20_000 });
        if (seeded.code !== 0) throw new Error(seeded.stdout + seeded.stderr);
      },
      beforeSave: async () => {
        await session!.sendText("first local turn");
        await session!.waitForReplyAndTurnEnd("LOCAL_PROVIDER_REPLY", TIMEOUT);
      },
    });
    try {
      await session!.sendText("/resume");
      await session!.waitForPane((pane) => pane.includes("enter resume"), TIMEOUT);
      await session!.sendKeys("Tab");
      await session!.waitForPane((pane) => pane.includes("seed folder session"), TIMEOUT);
      await session!.sendKeys("Enter");
      await session!.waitForPane((pane) => pane.includes("n open here"), TIMEOUT);

      fixture.saveCheck.release();
      // The resume clears the screen, so read the notice while it shows.
      const saved = await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      expect(saved).toContain(STALE_SAVED_ONLY);
      await session!.sendLiteralText("n");
      await session!.waitForPane((pane) => pane.includes("it now works in"), TIMEOUT);
      await session!.sendText("which provider answers");
      await session!.waitForPane(() => fixture.localModels.length > 2 || gateway!.requests.length > 0, TIMEOUT);
      expect(gateway!.requests).toHaveLength(0);
      expect(savedCredentialSource(home)).not.toBe("stored_key");
      expect(readFileSync(stderrPath!, "utf8")).toBe("");
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

// fx picks a local connection's credential at its first turn, and the
// gateway's at startup on its own; neither is the person's choice, so a key
// saved meanwhile still becomes the key in use.
tmuxTest(
  "an inline key save that lands after the first turn on a local provider still makes the key active",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-fresh-key-first-turn-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fixture = await startStaleKeySave(home, "local");
    try {
      await session!.sendText("first local turn");
      await session!.waitForReplyAndTurnEnd("LOCAL_PROVIDER_REPLY", TIMEOUT);

      fixture.saveCheck.release();
      await session!.waitForText("Saved the API key to profile file", TIMEOUT);
      const output = await session!.captureFullScrollback();
      expect(output).toContain("made it active");
      expect(output).not.toContain(STALE_SAVED_ONLY);
      expect(savedCredentialSource(home)).toBe("stored_key");
      expect(readFileSync(stderrPath!, "utf8")).toBe("");
    } finally {
      fixture.stop();
    }
  },
  60_000,
);

/** The last row of the composer, without the padding after its text. */
function lastComposerRow(pane: string): string | undefined {
  return pane.split("\n").filter((line) => line.startsWith("┃")).at(-1)?.trimEnd();
}

// Ctrl+U took the key line while the key saved, which closes the key column,
// so a `/provider` or `/login` command typed after it is the person's and the
// save's end keeps it (RULES D9).
for (const typed of ["/provider vercel", "/login vercel"] as const) {
  tmuxTest(
    `${typed.split(" ")[0]} typed after Ctrl+U took the key line while the key saved stays when the save ends`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-key-line-edit-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const fixture = await startStaleKeySave(home, "gateway");
      try {
        await session!.sendLiteralText(typed);
        await session!.waitForPane((pane) => lastComposerRow(pane) === `┃ ${typed}`, TIMEOUT);

        fixture.saveCheck.release();
        // The tick that writes the save's notice is the one that ends the
        // key column, so the composer below is what that end left.
        const saved = await session!.waitForText("Saved the API key to profile file", TIMEOUT);
        expect(lastComposerRow(saved)).toBe(`┃ ${typed}`);
        expect(saved).not.toContain("Saving the key");
        expect(readFileSync(join(home, ".fx", "api-key"), "utf8")).toBe(STALE_SAVE_KEY);
        const output = await session!.captureFullScrollback();
        expect(output).not.toContain(STALE_SAVE_KEY);
        expect(readFileSync(stderrPath!, "utf8")).toBe("");
      } finally {
        fixture.stop();
      }
    },
    60_000,
  );
}

// Ctrl+C and text typed after it reach fx in one read: the key field closes
// with its line on Ctrl+C, so the text lands in the composer (RULES D9).
tmuxTest(
  "Ctrl+C on the /provider key field and text in the same read keeps the text and saves no key",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-key-ctrl-c-text-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    session = await startFx(home, stderrPath, gateway, undefined, undefined, { FX_DISABLE_KEYCHAIN: "1" });
    await session.waitForComposer(TIMEOUT);

    await session.sendText("/provider vercel api-key new");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText("sk-half");
    await session.sendHexBytes(["03", "58", "59", "5a"]);
    const after = await session.waitForPane(
      (pane) => !pane.includes("Paste or type a key") && (lastComposerRow(pane) ?? "").includes("XYZ"),
      TIMEOUT,
    );
    expect(lastComposerRow(after)).toBe("┃ XYZ");
    expect(existsSync(join(home, ".fx", "api-key"))).toBe(false);
    expect(await session.captureFullScrollback()).not.toContain("sk-half");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "direct login persists ahead of the environment until the env key is selected",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-direct-login-preference-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      fakeGatewayFinalText(DIRECT_LOGIN_RESPONSE),
      fakeGatewayFinalText(RESTART_RESPONSE),
      fakeGatewayFinalText(ENV_RESPONSE),
    ]);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }] },
    );

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");

    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("Signed in to Vercel", TIMEOUT);
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Vercel Labs", TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    expect(savedCredentialSource(home)).toBe("fx_login");
    await session.sendText("use the direct login credential");
    await session.waitForText(DIRECT_LOGIN_RESPONSE, TIMEOUT);
    expect(gateway.requests[0].headers.get("authorization")).toBe(
      `Bearer ${ACQUIRED_LOGIN_TOKEN}`,
    );

    await session.kill();
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    await session.sendText("use the remembered direct login credential");
    await session.waitForText(RESTART_RESPONSE, TIMEOUT);
    expect(gateway.requests[1].headers.get("authorization")).toBe(
      `Bearer ${ACQUIRED_LOGIN_TOKEN}`,
    );

    await selectEnvKeyCredential(session);
    expect(savedCredentialSource(home)).toBe("ai_gateway_api_key");
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");

    await session.kill();
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    await session.sendText("use automatic precedence after restart");
    await session.waitForText(ENV_RESPONSE, TIMEOUT);
    expect(gateway.requests[2].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);

    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "Change team activates and persists fx login ahead of the environment",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-preference-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(LOGIN_RESPONSE)]);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      {
        teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
      },
    );
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");

    await openProviderPicker(session);
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("vercel-labs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Vercel Labs", TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    expect(savedCredentialSource(home)).toBe("fx_login");

    const savedAuth = savedFxLogin(home);
    expect(savedAuth.team_id).toBe("team_123");
    expect(savedAuth.team_slug).toBe("vercel-labs");

    await session.kill();
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    await session.sendText("use the selected team after restart");
    await session.waitForText(LOGIN_RESPONSE, TIMEOUT);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);

    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a prompt sent while a team switch prepares says Working with its seconds while it waits, then goes on the new team",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-switch-wait-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    // The launch's model list and the team pick's check come at once; the
    // list the team switch prepares waits, so its preparation is still
    // running when the prompt is sent.
    let modelCalls = 0;
    let holdFromCall = Number.POSITIVE_INFINITY;
    let releaseTeamModels!: () => void;
    const teamModels = new Promise<void>((resolve) => { releaseTeamModels = resolve; });
    gateway = startFakeGateway([fakeGatewayFinalText(LOGIN_RESPONSE)], {
      models: async () => {
        modelCalls += 1;
        if (modelCalls >= holdFromCall) await teamModels;
        return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
      },
    });
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }] },
    );
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);
    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
      await session.waitForComposer(TIMEOUT);
      await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
      // The next call is the team pick's check, and the one after it the
      // preparation's.
      holdFromCall = modelCalls + 2;

      await openProviderPicker(session);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("vercel-labs", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane(() => modelCalls >= holdFromCall, TIMEOUT);

      await session.sendText("send this on the new team");
      // The row says Working on the prompt's clock from Enter, whatever setup it waits for
      // (`src/core/output/turn_clock.zig` PromptClock).
      const waiting = await session.waitForPane((pane) => pane.includes("send this on the new team") && /Working \(\d+s\)/.test(pane), TIMEOUT);
      expect(waiting).not.toMatch(/Switching (provider|team)/);
      expect(gateway.requests).toHaveLength(0);

      releaseTeamModels();
      await session.waitForText("Changed Vercel team to Vercel Labs", TIMEOUT);
      await session.waitForText(LOGIN_RESPONSE, TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      releaseTeamModels();
    }
  },
  60_000,
);

tmuxTest(
  "API key and fx login coexist through selection, restart, login, and logout",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-lifecycle-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      fakeGatewayFinalText(ENV_RESPONSE),
      fakeGatewayFinalText(LOGIN_RESPONSE),
      fakeGatewayFinalText(RESTART_RESPONSE),
      fakeGatewayFinalText(DIRECT_LOGIN_RESPONSE),
      fakeGatewayFinalText(LOGOUT_FALLBACK_RESPONSE),
    ]);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }] },
    );
    writeKeyedSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
    const seededStore = fxLoginStoreSnapshot(home);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    const initial = await session.waitForComposer(TIMEOUT);
    expect(initial).not.toContain("Sign in with Vercel");
    expect(initial).not.toContain("Switch credential");

    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    await session.sendText("use normal startup precedence");
    await session.waitForText(ENV_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(fxLoginStoreSnapshot(home)).toEqual(seededStore);

    await selectFxLoginCredential(session);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    const selectedAuth = savedFxLogin(home);
    expect(selectedAuth.team_id).toBe("team_123");
    expect(selectedAuth.team_slug).toBe("vercel-labs");
    await session.sendText("use the selected login credential");
    await session.waitForText(LOGIN_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(2);
    expect(gateway.requests[1].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
    expect(savedFxLogin(home).team_slug).toBe("vercel-labs");

    const firstRunOutput = await session.captureFullScrollback();
    const firstRunStderr = readFileSync(stderrPath, "utf8");
    await session.kill();
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    // The switch above is remembered, so the restart keeps fx login rather than
    // letting AI_GATEWAY_API_KEY reclaim it through precedence.
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    expect(savedFxLogin(home).team_slug).toBe("vercel-labs");
    await session.sendText("use the remembered credential after restart");
    await session.waitForReplyAndTurnEnd(RESTART_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(3);
    expect(gateway.requests[2].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);

    // Acquiring a fresh login needs a signed-out state first; the remembered
    // seeded login would otherwise resolve straight into the team column.
    const revokedAtFirstLogout = completedRevocations(oauth).length;
    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    // The issuer revocation runs after the local sign-out, off the input loop,
    // so it finishes before the login's requests are counted.
    await waitForRevocations(oauth, revokedAtFirstLogout + 2);
    const oauthBase = oauth.requests.length;
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    const loginCompleted = await session.waitForPane(
      (pane) =>
        pane.includes("Signed in to Vercel") &&
        pane.includes("Vercel team · Search:") &&
        !pane.includes("Preparing sign-in…"),
      TIMEOUT,
    );
    expect(loginCompleted).not.toContain("Connections");
    expect(loginCompleted).toContain("Vercel team · Search:");
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Vercel Labs", TIMEOUT);
    const acquisition = oauth.requests
      .slice(oauthBase)
      .map((request) => `${request.method} ${request.path}`);
    expect(acquisition).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/device",
      "POST /oauth/token",
      "GET /v2/teams",
    ]);
    expect(oauth.requests[oauthBase + 3].authorization).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(oauth.requests[oauthBase + 1].clientId).toBe("test-client");
    expect(oauth.requests[oauthBase + 2].clientId).toBe("test-client");
    const acquiredAuth = savedFxLogin(home);
    expect(acquiredAuth.issuer).toBe(oauth.issuerUrl);
    expect(acquiredAuth.client_id).toBe("test-client");
    expect(acquiredAuth.access_token).toBe(ACQUIRED_LOGIN_TOKEN);
    expect(acquiredAuth.refresh_token).toBe("acquired-refresh-token");
    expect(statSync(fxLoginCredentialPath(home)!).mode & 0o777).toBe(0o600);
    expect(
      (await session.captureFullScrollback()).match(/Signed in to Vercel\./g) ?? [],
    ).toHaveLength(1);

    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "fx login");
    await session.sendText("direct login prompt");
    await session.waitForText(DIRECT_LOGIN_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(4);
    expect(gateway.requests[3].headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);

    const revokedBefore = completedRevocations(oauth).length;
    const signOuts = await scrollbackCount(session, "Signed out of fx.");
    await session.sendText("/logout");
    await waitForNewScrollbackText(session, "Signed out of fx.", signOuts);
    expect(anyFxLoginStored(home)).toBe(false);
    // The issuer revocation runs after the local sign-out, off the input loop.
    await waitForRevocations(oauth, revokedBefore + 2);
    expect(await session.captureFullScrollback()).not.toContain("remote session could not be revoked");
    expect(completedRevocations(oauth).slice(-2)).toEqual([
      { tokenTypeHint: "refresh_token", validForm: true },
      { tokenTypeHint: "access_token", validForm: true },
    ]);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    await session.sendText("use the API key after logout");
    await session.waitForText(LOGOUT_FALLBACK_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(5);
    expect(gateway.requests[4].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);

    const output = `${firstRunOutput}\n${await session.captureFullScrollback()}`;
    const stderr = `${firstRunStderr}${readFileSync(stderrPath, "utf8")}`;
    for (const secret of [
      ENV_TOKEN,
      LOGIN_TOKEN,
      ACQUIRED_LOGIN_TOKEN,
      "seeded-refresh-token",
      "acquired-refresh-token",
      oauth.providerDetail,
    ]) {
      expect(output).not.toContain(secret);
      expect(stderr).not.toContain(secret);
    }
    expect(stderr).toBe("");
  },
  60_000,
);

tmuxTest(
  "searched Vercel login team stays open and loads private models",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-team-models-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models(request) {
        const teamId = new URL(request.url).searchParams.get("teamId");
        const authenticated =
          request.headers.get("authorization") === `Bearer ${ACQUIRED_LOGIN_TOKEN}` &&
          teamId === "team_123";
        return [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          ...(authenticated
            ? [{ id: "private/blue-hornbill", type: "language", tags: ["tool-use"] }]
            : []),
        ];
      },
    });
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      {
        teams: [
          { id: "team_456", slug: "other-team", name: "Other Team" },
          { id: "team_123", slug: "example-internal-team", name: "Example Internal Team" },
        ],
      },
    );

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      tracePath,
      {
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_MODELS_URL: undefined,
        FX_TRACE_SCOPES: "auth,prompt,catalog",
      },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();

    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.sendKeys("Escape");
    const setupAfterSignIn = await session.waitForPane(
      (pane) => pane.includes("Setup") && /Connections\s+connected/.test(pane),
      TIMEOUT,
    );
    expect(setupAfterSignIn).toMatch(/^› Vercel team\s+choose a team$/m);
    expect(setupAfterSignIn).not.toContain("sign in to manage");
    await session.sendKeys("Enter");
    await session.waitForText("Vercel team · Search:", TIMEOUT);
    await session.resizeWindow(80, 5);
    await session.sendLiteralText("example");
    await session.waitForPane((pane) => pane.includes("Search: example"), TIMEOUT);
    const compactTeamPickerGrid = await session.capturePaneGrid();
    const compactSearchRow = compactTeamPickerGrid.findIndex((row) =>
      row.includes("Search: example"),
    );
    expect(compactSearchRow).toBeGreaterThanOrEqual(0);
    const compactSearchEnd =
      compactTeamPickerGrid[compactSearchRow]!.indexOf("Search: example") +
      "Search: example".length;
    expect(session.cursorPosition()).toEqual({ row: compactSearchRow, col: compactSearchEnd });

    await session.resizeWindow(80, 24);
    await session.waitForPane(
      (pane) =>
        pane.includes("Vercel team · Search:") &&
        pane.includes("Search: example") &&
        pane.includes("Example Internal Team") &&
        !pane.includes("Other Team"),
      TIMEOUT,
    );
    const teamPickerGrid = await session.capturePaneGrid();
    const searchRow = teamPickerGrid.findIndex((row) => row.includes("Search: example"));
    expect(searchRow).toBeGreaterThanOrEqual(0);
    const searchEnd =
      teamPickerGrid[searchRow]!.indexOf("Search: example") + "Search: example".length;
    expect(session.cursorPosition()).toEqual({ row: searchRow, col: searchEnd });
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Example Internal Team", TIMEOUT);
    // The public list, one check for each team when the list loads, the
    // pick's request, and the new team's list.
    await waitForModelRequestCount(gateway, 5);

    await session.sendText("/model");
    await session.waitForPane(
      (pane) =>
        pane.includes("private/blue-hornbill") &&
        !pane.includes("Authenticated model catalog loaded."),
      TIMEOUT,
    );

    for (const authenticatedRequest of gateway.modelRequests.slice(1)) {
      expect(authenticatedRequest.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(authenticatedRequest.headers.get("x-vercel-ai-gateway-team")).toBeNull();
    }
    const askedTeams = gateway.modelRequests.slice(1).map((request) => new URL(request.url).searchParams.get("teamId"));
    // Only the list-load check asks about the other team.
    expect(askedTeams.filter((team) => team === "team_456")).toHaveLength(1);
    expect(askedTeams.filter((team) => team === "team_123")).toHaveLength(3);
    expect(gateway.modelRequests).toHaveLength(5);
    const trace = readFileSync(tracePath, "utf8");
    const catalogEvents = trace.split("\n").filter((line) =>
      line.includes("[catalog] event=model_catalog_load ")
    );
    expect(catalogEvents.at(-1)).toContain(
      "requested_access=authenticated credential_source=fx_login effective_access=authenticated",
    );
    for (const secret of [ACQUIRED_LOGIN_TOKEN, "team_123", "example-internal-team"]) {
      expect(trace).not.toContain(secret);
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "model catalog warmup follows auth source changes exactly once",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-catalog-lifecycle-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    expect(gateway.modelRequests).toHaveLength(1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);

    await selectFxLoginCredential(session);
    await waitForModelRequestCount(gateway, 2);
    expect(gateway.modelRequests).toHaveLength(2);
    expect(gateway.modelRequests[1].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[1].headers.get("x-vercel-ai-gateway-team")).toBeNull();

    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    await waitForModelRequestCount(gateway, 3);
    expect(gateway.modelRequests).toHaveLength(3);
    expect(gateway.modelRequests[2].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test(
  "fx login falls back once when a custom OAuth client is invalid",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-client-fallback-"));
    writeSeededFxLogin(home);
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      {
        deviceError: "invalid_client",
        teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }],
      },
    );

    const result = await runFx(["login"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_OAUTH_CLIENT_ID: "test-client",
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      },
      timeoutMs: TIMEOUT,
    });

    expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
    expect(result.stdout).toContain("Signed in to Vercel.");
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/device",
      "POST /oauth/device",
      "POST /oauth/token",
      "GET /v2/teams",
    ]);
    const deviceRequests = oauth.requests.filter(
      (request) => request.path === "/oauth/device",
    );
    expect(deviceRequests).toHaveLength(2);
    expect(deviceRequests[0].clientId).toBe("test-client");
    const fallbackClientId = deviceRequests[1].clientId;
    expect(fallbackClientId).toBeDefined();
    expect(fallbackClientId).not.toBe("test-client");
    const tokenRequests = oauth.requests.filter(
      (request) => request.path === "/oauth/token",
    );
    expect(tokenRequests).toHaveLength(1);
    expect(tokenRequests[0].clientId).toBe(fallbackClientId);

    const persisted = savedFxLogin(home);
    expect(persisted.client_id).toBe(fallbackClientId);
    expect(persisted.access_token).toBe(ACQUIRED_LOGIN_TOKEN);
    expect(persisted.team_id).toBe("team_123");
    expect(persisted.team_slug).toBe("vercel-labs");
    expect(statSync(fxLoginCredentialPath(home)!).mode & 0o777).toBe(0o600);
    expect(savedCredentialSource(home)).toBe("fx_login");
    // A login is saved, so fx asks about the new login's team before the
    // save, then loads the model list for the provider.
    expect(gateway.modelRequests).toHaveLength(2);
    for (const request of gateway.modelRequests) {
      expect(request.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(request.headers.get("x-vercel-ai-gateway-team")).toBeNull();
      expect(new URL(request.url).searchParams.get("teamId")).toBe("team_123");
    }
    expect(result.stdout.match(/Code: TEST-CODE/g) ?? []).toHaveLength(1);
    expect(result.stdout).not.toContain(oauth.providerDetail);
    expect(result.stderr).toBe("");
  },
  60_000,
);

test(
  "fx teams validates Gateway before committing and persists fx login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-cli-teams-validation-"));
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }] },
    );
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_old");

    const result = await runFx(["teams"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      },
      timeoutMs: TIMEOUT,
    });

    expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
    expect(result.stdout).toContain("Selected Vercel team: Vercel Labs (vercel-labs).");
    expect(savedCredentialSource(home)).toBe("fx_login");
    const persisted = savedFxLogin(home);
    expect(persisted.team_id).toBe("team_123");
    expect(persisted.team_slug).toBe("vercel-labs");
    // The check when the list loads, the pick's request, and the switch's.
    expect(gateway.modelRequests).toHaveLength(3);
    for (const request of gateway.modelRequests) {
      expect(request.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
      expect(new URL(request.url).searchParams.get("teamId")).toBe("team_123");
    }
  },
  60_000,
);

test(
  "fx teams preserves the previous team when Gateway rejects the candidate",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-cli-teams-rejected-"));
    gateway = startFakeGateway([], {
      models: () => new Response("rejected", { status: 401 }),
    });
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { teams: [{ id: "team_123", slug: "vercel-labs", name: "Vercel Labs" }] },
    );
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_old");

    const result = await runFx(["teams"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      },
      timeoutMs: TIMEOUT,
    });

    expect(result.code).toBe(1);
    expect(result.stdout).not.toContain("Selected Vercel team");
    expect(result.stderr).toContain("selected team could not access AI Gateway");
    expect(savedCredentialSource(home)).toBeUndefined();
    const persisted = savedFxLogin(home);
    expect(persisted.team_id).toBe("team_old");
  },
  60_000,
);

test("fx logout clears a remembered fx login source", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-cli-logout-preference-"));
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ credential_source: "fx_login" }) + "\n",
    { mode: 0o600 },
  );

  const result = await runFx(["logout"], {
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
    },
    timeoutMs: TIMEOUT,
  });

  expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
  expect(result.stdout).toContain("Signed out of fx.");
  expect(savedCredentialSource(home)).toBeUndefined();
  expect(anyFxLoginStored(home)).toBe(false);
});

test("fx models does not retry anonymously for an explicit credential", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-cli-models-explicit-auth-"));
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, "https://vercel.com", "team_123");
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ credential_source: "fx_login" }) + "\n",
    { mode: 0o600 },
  );
  let calls = 0;
  gateway = startFakeGateway([], {
    models: () => {
      calls += 1;
      if (calls === 1) return new Response("rejected", { status: 401 });
      return [{ id: "public/fallback", type: "language", tags: ["tool-use"] }];
    },
  });

  const result = await runFx(["models", "--json"], {
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    },
    timeoutMs: TIMEOUT,
  });

  expect(result.code).toBe(1);
  expect(calls).toBe(1);
  expect(result.stdout).not.toContain("public/fallback");
  expect(result.stdout).toContain("AuthenticationRejected");
});

test("status never substitutes an environment key for a missing explicit login", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-cli-status-strict-source-"));
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ credential_source: "fx_login" }) + "\n",
    { mode: 0o600 },
  );

  const result = await runFx(["status", "--json"], {
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
    },
    timeoutMs: TIMEOUT,
  });

  expect(result.code).toBe(0);
  const status = JSON.parse(result.stdout) as { auth: string };
  expect(status.auth).toBe("missing");
  expect(result.stdout).not.toContain("AI_GATEWAY_API_KEY");
});

test(
  "Codex CLI browser login fetches raw models and replays one 401 without Gateway leakage",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-codex-cli-login-"));
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth({ unauthorizedResponses: 1 });
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...chatgptOauth.env,
    };

    const login = await runCodexLoginWithBrowser(env);
    expect(login.code, `stdout: ${login.stdout}\nstderr: ${login.stderr}`).toBe(0);
    expect(login.stdout).toContain(
      "Signed in with Codex.\nNew chats now use Codex with gpt-5.6-sol. To go back, run fx provider gateway.\n",
    );
    expect(login.stdout).not.toContain("Code:");
    expect(login.stderr).toBe("");

    const authPath = join(home, ".fx", "chatgpt-auth.json");
    expect(existsSync(authPath)).toBe(true);
    expect(statSync(authPath).mode & 0o077).toBe(0);
    const settingsPath = join(home, ".fx", "settings.json");
    const selected = JSON.parse(readFileSync(settingsPath, "utf8"));
    expect(selected.provider).toBe("codex");
    expect(selected.models.codex).toBe("gpt-5.6-sol");

    const models = await runFx(["models", "--json"], { env, timeoutMs: TIMEOUT });
    const modelIds = (JSON.parse(models.stdout) as { models: Array<{ id: string }> }).models
      .map((model) => model.id);
    expect(modelIds).toContain("gpt-5.6-sol");
    expect(modelIds).toContain("gpt-5.6-luna");
    expect(modelIds).toContain("gpt-5.4-mini");
    expect(modelIds.some((id) => id.includes("openai-codex/"))).toBe(false);

    const ask = await runFx(["ask", "--json", "--auto", "--no-save", "Answer directly."], {
      env,
      timeoutMs: TIMEOUT,
    });
    expect(ask.code, `stdout: ${ask.stdout}\nstderr: ${ask.stderr}`).toBe(0);
    expect(ask.stdout).toContain("CHATGPT_DIRECT_RESPONSE");
    const responses = chatgptOauth.requests.filter((request) => request.path === "/chatgpt/responses");
    expect(responses).toHaveLength(2);
    expect(responses[0]!.body).toBe(responses[1]!.body);
    expect(responses[0]!.authorization).toBe(`Bearer ${chatgptOauth.accessToken}`);
    for (const request of [...gateway.requests, ...gateway.modelRequests]) {
      expect(request.headers.get("authorization")).not.toBe(`Bearer ${chatgptOauth.accessToken}`);
    }

    const gatewayRequestsBeforeImage = gateway.requests.length;
    const gatewayModelRequestsBeforeImage = gateway.modelRequests.length;
    const imageAsk = await runFx([
      "ask",
      "--json",
      "--auto",
      "--no-save",
      "--image",
      join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"),
      "Read the attached image directly.",
    ], {
      env,
      timeoutMs: TIMEOUT,
    });
    expect(imageAsk.code, `stdout: ${imageAsk.stdout}\nstderr: ${imageAsk.stderr}`).toBe(0);
    expect(imageAsk.stdout).toContain("CHATGPT_DIRECT_RESPONSE");
    const imageResponses = chatgptOauth.requests.filter(
      (request) => request.path === "/chatgpt/responses",
    );
    expect(imageResponses).toHaveLength(3);
    const imageBody = imageResponses[2]!.body ?? "";
    expect(imageBody.match(/"type":"input_image"/g)).toHaveLength(1);
    expect(imageBody).toContain("data:image/png;base64,");
    expect(imageBody).not.toContain('"name":"vision"');
    expect(gateway.requests).toHaveLength(gatewayRequestsBeforeImage);
    expect(gateway.modelRequests).toHaveLength(gatewayModelRequestsBeforeImage);

    const tokenRequestsBeforeRoundTrip = chatgptOauth.requests.filter(
      (request) => request.path === "/chatgpt/token",
    ).length;
    expect((await runFx(["provider", "gateway"], { env, timeoutMs: TIMEOUT })).code).toBe(0);
    expect((await runFx(["provider", "codex"], { env, timeoutMs: TIMEOUT })).code).toBe(0);
    expect(chatgptOauth.requests.filter((request) => request.path === "/chatgpt/token"))
      .toHaveLength(tokenRequestsBeforeRoundTrip);

    const logout = await runFx(["logout", "codex"], { env, timeoutMs: TIMEOUT });
    expect(logout.code).toBe(0);
    expect(logout.stdout).toContain("Signed out of Codex.");
    expect(existsSync(authPath)).toBe(false);
  },
  60_000,
);

function withoutSavedModelEnv(
  testHome: string,
  provider: "codex" | "grok",
  providerEnv: Record<string, string>,
): Record<string, string | undefined> {
  return {
    HOME: testHome,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_PROVIDER: provider,
    FX_MODEL: undefined,
    ...providerEnv,
  };
}

function codexResponseModels(oauth: ReturnType<typeof startFakeChatGptOAuth>): Array<string | undefined> {
  return oauth.requests
    .filter((request) => request.path === "/chatgpt/responses")
    .map((request) => (JSON.parse(request.body ?? "{}") as { model?: string }).model);
}

test("Codex runs from FX_MODEL or --model without a saved model and saves neither", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-run-model-"));
  writeSeededChatGptLogin(home);
  chatgptOauth = startFakeChatGptOAuth();
  const env = withoutSavedModelEnv(home, "codex", chatgptOauth.env);

  const status = await runFx(["status", "--json"], { env: { ...env, FX_MODEL: "gpt-5.6-luna" }, timeoutMs: TIMEOUT });
  expect(status.code, `stdout: ${status.stdout}\nstderr: ${status.stderr}`).toBe(0);
  expect(JSON.parse(status.stdout)).toMatchObject({ model: "gpt-5.6-luna", model_origin: "FX_MODEL" });

  const envAsk = await runFx(["ask", "--json", "--no-save", "Answer directly."], {
    env: { ...env, FX_MODEL: "gpt-5.6-luna" },
    timeoutMs: TIMEOUT,
  });
  expect(envAsk.code, `stdout: ${envAsk.stdout}\nstderr: ${envAsk.stderr}`).toBe(0);
  expect(envAsk.stdout).toContain("CHATGPT_DIRECT_RESPONSE");

  const flagAsk = await runFx(["ask", "--json", "--no-save", "--model", "gpt-5.4-mini", "Answer directly."], {
    env,
    timeoutMs: TIMEOUT,
  });
  expect(flagAsk.code, `stdout: ${flagAsk.stdout}\nstderr: ${flagAsk.stderr}`).toBe(0);
  expect(flagAsk.stdout).toContain("CHATGPT_DIRECT_RESPONSE");

  expect(codexResponseModels(chatgptOauth)).toEqual(["gpt-5.6-luna", "gpt-5.4-mini"]);
  expect(existsSync(join(home, ".fx", "settings.json"))).toBe(false);
});

test("Codex without a model explains the fix and fx provider codex saves one", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-missing-model-"));
  writeSeededChatGptLogin(home);
  chatgptOauth = startFakeChatGptOAuth();
  const env = withoutSavedModelEnv(home, "codex", chatgptOauth.env);
  const guidance = "no Codex model is selected; run `fx provider codex` to choose one, or set a model for this run with --model or FX_MODEL";

  const status = await runFx(["status"], { env, timeoutMs: TIMEOUT });
  expect(status.code).toBe(1);
  expect(status.stderr).toBe(`fx: ${guidance}\n`);

  const ask = await runFx(["ask", "--no-save", "Answer directly."], { env, timeoutMs: TIMEOUT });
  expect(ask.code).toBe(1);
  expect(ask.stderr).toContain(`fx ask: ${guidance}`);

  const askJson = await runFx(["ask", "--json", "--no-save", "Answer directly."], { env, timeoutMs: TIMEOUT });
  expect(askJson.code).toBe(1);
  expect((JSON.parse(askJson.stdout) as { error: string }).error).toBe("CodexModelNotSelected");
  expect(codexResponseModels(chatgptOauth)).toEqual([]);

  // FX_PROVIDER=codex makes Codex the selected provider, but it has no saved model yet.
  const repair = await runFx(["provider", "codex"], { env, timeoutMs: TIMEOUT });
  expect(repair.code, `stdout: ${repair.stdout}\nstderr: ${repair.stderr}`).toBe(0);
  expect(repair.stdout).not.toContain("already selected");
  const saved = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
  expect(saved.provider).toBe("codex");
  expect(saved.models.codex).toBe("gpt-5.6-sol");

  const repaired = await runFx(["status", "--json"], { env, timeoutMs: TIMEOUT });
  expect(repaired.code, repaired.stderr).toBe(0);
  expect(JSON.parse(repaired.stdout)).toMatchObject({ model: "gpt-5.6-sol", model_origin: "settings" });

  const again = await runFx(["provider", "codex"], { env, timeoutMs: TIMEOUT });
  expect(again.code).toBe(0);
  expect(again.stdout).toContain("Codex is already selected.");
});

test("Grok runs from FX_MODEL or --model without a saved model and fx provider grok saves one", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-run-model-"));
  const grok = startFakeGrokOAuth();
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    const env = withoutSavedModelEnv(home, "grok", grok.env);
    const responseModels = () => grok.requests
      .filter((request) => request.path === "/v1/responses")
      .map((request) => (JSON.parse(request.body ?? "{}") as { model?: string }).model);

    const missing = await runFx(["status"], { env, timeoutMs: TIMEOUT });
    expect(missing.code).toBe(1);
    expect(missing.stderr).toBe("fx: no Grok model is selected; run `fx provider grok` to choose one, or set a model for this run with --model or FX_MODEL\n");

    const status = await runFx(["status", "--json"], { env: { ...env, FX_MODEL: "grok-4.6" }, timeoutMs: TIMEOUT });
    expect(status.code, status.stderr).toBe(0);
    expect(JSON.parse(status.stdout)).toMatchObject({ model: "grok-4.6", model_origin: "FX_MODEL" });

    const flagAsk = await runFx(["ask", "--json", "--no-save", "--model", "grok-4.6", "Answer directly."], { env, timeoutMs: TIMEOUT });
    expect(flagAsk.code, `stdout: ${flagAsk.stdout}\nstderr: ${flagAsk.stderr}`).toBe(0);
    expect(flagAsk.stdout).toContain("GROK_DIRECT_RESPONSE");
    const envAsk = await runFx(["ask", "--json", "--no-save", "Answer directly."], { env: { ...env, FX_MODEL: "grok-4.20" }, timeoutMs: TIMEOUT });
    expect(envAsk.code, `stdout: ${envAsk.stdout}\nstderr: ${envAsk.stderr}`).toBe(0);
    expect(responseModels()).toEqual(["grok-4.6", "grok-4.20"]);
    expect(existsSync(join(home, ".fx", "settings.json"))).toBe(false);

    const repair = await runFx(["provider", "grok"], { env, timeoutMs: TIMEOUT });
    expect(repair.code, `stdout: ${repair.stdout}\nstderr: ${repair.stderr}`).toBe(0);
    expect(repair.stdout).not.toContain("already selected");
    const saved = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
    expect(saved.provider).toBe("grok");
    expect(typeof saved.models.grok).toBe("string");
    const repaired = await runFx(["status", "--json"], { env, timeoutMs: TIMEOUT });
    expect(repaired.code, repaired.stderr).toBe(0);
    expect(JSON.parse(repaired.stdout)).toMatchObject({ model: saved.models.grok, model_origin: "settings" });
  } finally {
    grok.stop();
  }
});

tmuxTest(
  "a Codex session started from FX_PROVIDER and FX_MODEL resumes from them alone",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-codex-env-resume-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    writeSeededChatGptLogin(home);
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth();
    const workspace = join(home, "workspace");
    mkdirSync(workspace);
    const env = { ...withoutSavedModelEnv(home, "codex", chatgptOauth.env), FX_MODEL: "gpt-5.6-luna" };

    const first = await runFx(["ask", "--json", "Answer directly."], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(first.code, `stdout: ${first.stdout}\nstderr: ${first.stderr}`).toBe(0);
    const sessionId = (JSON.parse(first.stdout) as { session_id: string }).session_id;
    const resumed = await runFx(["ask", "--json", "--resume", sessionId, "Continue."], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(resumed.code, `stdout: ${resumed.stdout}\nstderr: ${resumed.stderr}`).toBe(0);

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      { ...chatgptOauth.env, FX_PROVIDER: "codex", FX_MODEL: "gpt-5.6-luna" },
      workspace,
      sessionId,
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Continue again.");
    const deadline = Date.now() + TIMEOUT;
    while (codexResponseModels(chatgptOauth).length < 3 && Date.now() < deadline) await Bun.sleep(50);

    expect(codexResponseModels(chatgptOauth)).toEqual(["gpt-5.6-luna", "gpt-5.6-luna", "gpt-5.6-luna"]);
    expect(gateway.requests).toHaveLength(0);
    const settingsPath = join(home, ".fx", "settings.json");
    if (existsSync(settingsPath)) {
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).models?.codex).toBeUndefined();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "interactive --provider codex --model starts without a saved Codex model",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-codex-launch-model-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    writeSeededChatGptLogin(home);
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth();

    session = await startFx(
      home,
      stderrPath,
      gateway,
      undefined,
      undefined,
      { ...chatgptOauth.env, FX_MODEL: undefined },
      undefined,
      undefined,
      ["--provider", "codex", "--model", "gpt-5.6-luna"],
    );
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Answer directly.");
    await session.waitForText("CHATGPT_DIRECT_RESPONSE", TIMEOUT);

    const models = codexResponseModels(chatgptOauth);
    expect(models.length).toBeGreaterThan(0);
    expect(models.every((model) => model === "gpt-5.6-luna")).toBe(true);
    expect(gateway.requests).toHaveLength(0);
    const settingsPath = join(home, ".fx", "settings.json");
    if (existsSync(settingsPath)) {
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).models?.codex).toBeUndefined();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test(
  "Grok CLI browser login fetches subscription models and replays one account-stable 401",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-cli-login-"));
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth({ unauthorizedResponses: 1 });
    try {
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        ...grok.env,
      };

      const login = await runGrokLoginWithBrowser(env);
      expect(login.code, `stdout: ${login.stdout}\nstderr: ${login.stderr}`).toBe(0);
      expect(login.stdout).toContain(
        "Signed in with Grok.\nNew chats now use Grok with grok-4.20. To go back, run fx provider gateway.\n",
      );
      expect(login.stderr).toBe("");

      const authPath = join(home, ".fx", "grok-auth.json");
      expect(existsSync(authPath)).toBe(true);
      expect(statSync(authPath).mode & 0o077).toBe(0);
      const settings = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
      expect(settings.provider).toBe("grok");
      expect(settings.models.grok).toBe("grok-4.20");

      const models = await runFx(["models", "--json"], { env, timeoutMs: TIMEOUT });
      const modelIds = (JSON.parse(models.stdout) as { models: Array<{ id: string }> }).models
        .map((model) => model.id);
      expect(modelIds).toEqual(["grok-4.20", "grok-4.6"]);
      const subscriptionCatalogRequests = grok.requests.filter((request) => request.path === "/v1/models");
      expect(subscriptionCatalogRequests.length).toBeGreaterThan(0);
      for (const request of subscriptionCatalogRequests) {
        expect(request.tokenAuth).toBe("xai-grok-cli");
        expect(request.userId).toBe("acct_grok_e2e");
      }
      const modalityRequests = grok.requests.filter((request) => request.path === "/v1/language-models");
      expect(modalityRequests.length).toBeGreaterThan(0);
      for (const request of modalityRequests) {
        expect(request.tokenAuth).toBeNull();
        expect(request.userId).toBeNull();
      }

      const ask = await runFx(["ask", "--json", "--auto", "Answer directly."], {
        env,
        timeoutMs: TIMEOUT,
      });
      expect(ask.code, `stdout: ${ask.stdout}\nstderr: ${ask.stderr}`).toBe(0);
      expect(ask.stdout).toContain("GROK_DIRECT_RESPONSE");
      const responses = grok.requests.filter((request) => request.path === "/v1/responses");
      expect(responses).toHaveLength(2);
      expect(responses[0]!.body).toBe(responses[1]!.body);
      expect(responses[0]!.conversationId).toBeTruthy();
      expect(responses[0]!.conversationId).toBe(responses[1]!.conversationId);
      expect(responses[0]!.authorization).toBe(`Bearer ${grok.initialAccessToken}`);
      expect(responses[1]!.authorization).toBe(`Bearer ${grok.refreshedAccessToken}`);
      for (const request of responses) {
        expect(request.tokenAuth).toBe("xai-grok-cli");
        expect(request.authenticateResponse).toBe("authenticate-response");
        expect(request.clientIdentifier).toBe("fx");
        expect(request.clientVersion).toBe(pinnedClientVersions.grok);
        expect(request.modelOverride).toBe("grok-4.20");
        expect(request.grokUserId).toBe("acct_grok_e2e");
        expect(request.userId).toBeNull();
      }
      expect(grok.tokenCalls()).toBe(2);
      const userinfo = grok.requests.filter((request) => request.path === "/oauth2/userinfo");
      expect(userinfo).toHaveLength(2);
      for (const request of [...gateway.requests, ...gateway.modelRequests]) {
        expect(request.headers.get("authorization")).not.toContain("grok-");
      }

      expect((await runFx(["provider", "gateway"], { env, timeoutMs: TIMEOUT })).code).toBe(0);
      expect((await runFx(["provider", "grok"], { env, timeoutMs: TIMEOUT })).code).toBe(0);
      expect(grok.tokenCalls()).toBe(2);

      const logout = await runFx(["logout", "grok"], { env, timeoutMs: TIMEOUT });
      expect(logout.code, `stdout: ${logout.stdout}\nstderr: ${logout.stderr}`).toBe(0);
      expect(logout.stdout).toContain("Signed out of Grok.");
      expect(grok.requests.some((request) => request.path === "/oauth2/revoke")).toBe(true);
      expect(existsSync(authPath)).toBe(false);
    } finally {
      grok.stop();
    }
  },
  60_000,
);

test(
  "Grok CLI browser login signs in a Team account from its access token and keeps the Team on refresh",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-cli-team-"));
    gateway = startFakeGateway([]);
    const team = "team_grok_e2e";
    const grok = startFakeGrokOAuth({ unauthorizedResponses: 1, teamPrincipalId: team });
    try {
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        ...grok.env,
      };

      const login = await runGrokLoginWithBrowser(env);
      expect(login.code, `stdout: ${login.stdout}\nstderr: ${login.stderr}`).toBe(0);
      expect(login.stdout).toContain("Signed in with Grok.");
      expect(login.stderr).toBe("");
      const authPath = join(home, ".fx", "grok-auth.json");
      expect(JSON.parse(readFileSync(authPath, "utf8")).account_id).toBe(team);
      const catalog = grok.requests.filter((request) => request.path === "/v1/models");
      expect(catalog.length).toBeGreaterThan(0);
      for (const request of catalog) expect(request.userId).toBe(team);

      // The first model request gets a 401, so fx refreshes the Team login and sends it again.
      const ask = await runFx(["ask", "--json", "--auto", "Answer directly."], { env, timeoutMs: TIMEOUT });
      expect(ask.code, `stdout: ${ask.stdout}\nstderr: ${ask.stderr}`).toBe(0);
      expect(ask.stdout).toContain("GROK_DIRECT_RESPONSE");
      const refreshes = grok.requests.filter((request) =>
        request.path === "/oauth2/token" && new URLSearchParams(request.body ?? "").get("grant_type") === "refresh_token"
      );
      expect(refreshes).toHaveLength(1);
      const form = new URLSearchParams(refreshes[0]!.body ?? "");
      expect(form.get("principal_type")).toBe("Team");
      expect(form.get("principal_id")).toBe(team);
      const responses = grok.requests.filter((request) => request.path === "/v1/responses");
      expect(responses).toHaveLength(2);
      expect(responses[0]!.authorization).toBe(`Bearer ${grok.initialAccessToken}`);
      expect(responses[1]!.authorization).toBe(`Bearer ${grok.refreshedAccessToken}`);
      for (const request of responses) expect(request.grokUserId).toBe(team);
      expect(JSON.parse(readFileSync(authPath, "utf8")).account_id).toBe(team);
      // userinfo refuses Team tokens, so fx never asks it.
      expect(grok.requests.filter((request) => request.path === "/oauth2/userinfo")).toHaveLength(0);
      expect(grok.tokenCalls()).toBe(2);
    } finally {
      grok.stop();
    }
  },
  60_000,
);

/**
 * Signs in a Grok Team, then sends a request that gets a 401. fx refreshes the
 * login, and the refresh reply names `refreshTeamPrincipalId` instead of the Team.
 */
async function runGrokTeamRefreshRefusal(refreshTeamPrincipalId: string | null): Promise<void> {
  home = mkdtempSync(join(tmpdir(), "fx-grok-cli-team-refused-"));
  gateway = startFakeGateway([]);
  const team = "team_grok_e2e";
  const grok = startFakeGrokOAuth({ unauthorizedResponses: 1, teamPrincipalId: team, refreshTeamPrincipalId });
  try {
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...grok.env,
    };

    const login = await runGrokLoginWithBrowser(env);
    expect(login.code, `stdout: ${login.stdout}\nstderr: ${login.stderr}`).toBe(0);
    expect(login.stdout).toContain("Signed in with Grok.");
    const authPath = join(home, ".fx", "grok-auth.json");
    expect(JSON.parse(readFileSync(authPath, "utf8")).account_id).toBe(team);

    // The first model request gets a 401, so fx refreshes the login, and the refresh is refused.
    const tracePath = join(home, "trace.log");
    const ask = await runFx(["ask", "--json", "--auto", "Answer directly."], {
      env: { ...env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "auth" },
      timeoutMs: TIMEOUT,
    });
    expect(ask.code, `stdout: ${ask.stdout}\nstderr: ${ask.stderr}`).toBe(1);
    expect(ask.stdout).toContain("Grok subscription authentication failed");
    expect(ask.stdout).not.toContain("GROK_DIRECT_RESPONSE");
    // The person sees only the failed request, so the trace tells why the login went.
    expect(readFileSync(tracePath, "utf8")).toContain("Grok refresh failed reason=account_changed saved_login=clear");

    const refreshes = grok.requests.filter((request) =>
      request.path === "/oauth2/token" && new URLSearchParams(request.body ?? "").get("grant_type") === "refresh_token"
    );
    expect(refreshes).toHaveLength(1);
    // The other account's token is never sent, so the request is not replayed.
    const responses = grok.requests.filter((request) => request.path === "/v1/responses");
    expect(responses).toHaveLength(1);
    expect(responses[0]!.authorization).toBe(`Bearer ${grok.initialAccessToken}`);
    expect(existsSync(authPath)).toBe(false);
    expect(gateway.requests).toHaveLength(0);
    expect(grok.tokenCalls()).toBe(2);
  } finally {
    grok.stop();
  }
}

test(
  "a Grok Team login whose refresh returns another Team is refused, and its saved login is deleted",
  async () => {
    await runGrokTeamRefreshRefusal("team_grok_other");
  },
  60_000,
);

test(
  "a Grok Team login whose refresh returns a personal account is refused, and its saved login is deleted",
  async () => {
    await runGrokTeamRefreshRefusal(null);
  },
  60_000,
);

test(
  "Grok CLI accepts an authorization code copied from the browser",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-cli-code-"));
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth();
    try {
      const result = await runGrokLoginWithBrowser({
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        ...grok.env,
      }, "grok-code");

      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("Signed in with Grok.");
      expect(result.stdout).not.toContain("grok-code");
      expect(result.stderr).toBe("");
      expect(grok.tokenCalls()).toBe(1);
      expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
    } finally {
      grok.stop();
    }
  },
  15_000,
);

test("Grok logout removes local credentials when remote revocation fails", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-logout-revoke-failure-"));
  const grok = startFakeGrokOAuth({ revokeStatus: 503 });
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
      { mode: 0o600 },
    );
    const authPath = join(home, ".fx", "grok-auth.json");
    const result = await runFx(["logout", "grok"], {
      env: {
        HOME: home,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_TEST_GROK_REVOKE_URL: grok.env.FX_TEST_GROK_REVOKE_URL,
      },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
    expect(result.stdout).toContain("Signed out of Grok.");
    expect(result.stderr).toContain("remote revocation could not be confirmed");
    expect(existsSync(authPath)).toBe(false);
    expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider)
      .toBe("grok");
    const ask = await runFx(["ask", "--json", "--no-save", "Still Grok?"], {
      env: { HOME: home, FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0" },
      timeoutMs: TIMEOUT,
    });
    expect(ask.code).toBe(1);
    expect(ask.stderr).toContain("fx login grok");
  } finally {
    grok.stop();
  }
});

test("Grok logout survives a revocation answer still arriving at its limit", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-logout-revoke-drip-"));
  const grok = startFakeGrokOAuth({ revokeDrip: true });
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    const authPath = join(home, ".fx", "grok-auth.json");
    const result = await runFx(["logout", "grok"], {
      env: {
        HOME: home,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_TEST_GROK_REVOKE_URL: grok.env.FX_TEST_GROK_REVOKE_URL,
      },
      timeoutMs: 40_000,
    });
    expect(result.stderr).not.toContain("panic");
    expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
    expect(result.stdout).toContain("Signed out of Grok.");
    expect(result.stderr).toContain("remote revocation could not be confirmed");
    expect(existsSync(authPath)).toBe(false);
    expect(grok.requests.filter((request) => request.path === "/oauth2/revoke")).toHaveLength(1);
  } finally {
    grok.stop();
  }
}, 60_000);

test("Grok logout removes malformed and unsafe local credentials", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-logout-unreadable-"));
  const grok = startFakeGrokOAuth();
  try {
    const authPath = join(home, ".fx", "grok-auth.json");
    for (const failure of ["malformed", "unsafe"]) {
      writeSeededGrokLogin(home, grok.initialAccessToken);
      if (failure === "malformed") writeFileSync(authPath, "{invalid-json");
      else chmodSync(authPath, 0o644);

      const result = await runFx(["logout", "grok"], {
        env: {
          HOME: home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_TEST_GROK_REVOKE_URL: grok.env.FX_TEST_GROK_REVOKE_URL,
        },
        timeoutMs: TIMEOUT,
      });
      expect(result.code, result.stderr).toBe(0);
      expect(result.stdout).toContain("Signed out of Grok.");
      expect(result.stderr).toContain("remote revocation could not be confirmed");
      expect(existsSync(authPath)).toBe(false);
      expect(grok.requests).toHaveLength(0);
      expect(result.stderr).not.toContain(grok.initialAccessToken);
    }
  } finally {
    grok.stop();
  }
});

const CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann";
const CODEX_REVOCATION_WARNING = "fx logout: local Codex session removed, but remote revocation could not be confirmed";
/** What a logout warning adds when fx kept the token to revoke it later. */
const RETRY_LATER = "fx will try again later";
const CODEX_PENDING_FILE = "chatgpt-revocations.json";

function codexLogoutEnv(testHome: string, revokeUrl: string): Record<string, string | undefined> {
  return {
    HOME: testHome,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_TEST_CHATGPT_REVOKE_URL: revokeUrl,
  };
}

/**
 * Starts `fx <args>` in a terminal and prints its exit status after it. The
 * command keeps the pane open itself: the launch that `remainOnExit` gates
 * can drop the first line of a command that writes at once.
 */
const FX_EXITED = "fx exited with";
function startOnTerminal(args: string, env: Record<string, string | undefined>): Promise<TmuxSession> {
  return TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} ${args}; echo "${FX_EXITED} $?"; sleep 60`, env });
}

/**
 * Runs `fx logout` in a terminal against a provider that answers its
 * revocation after `REVOKE_DELAY_MS`. Checks that the wait line is on screen
 * before the sign-out line, and that fx then exits with status 0.
 */
const REVOKE_DELAY_MS = 3_000;
async function expectLogoutWaitLine(
  args: string,
  env: Record<string, string | undefined>,
  waitLine: string,
  signedOut: string,
): Promise<void> {
  const session = await startOnTerminal(args, env);
  try {
    await session.waitForText(waitLine, 10_000);
    // The provider has not answered yet, so fx is still waiting.
    expect(await session.capturePane()).not.toContain(signedOut);
    await session.waitForText(`${FX_EXITED} `, 20_000);
    const pane = await session.capturePane();
    expect(pane).toContain(`${FX_EXITED} 0`);
    expect(pane.indexOf(waitLine)).toBeLessThan(pane.indexOf(signedOut));
    expect(pane).not.toContain("could not be");
  } finally {
    await session.kill();
  }
}

tmuxTest("fx logout codex on a terminal says it waits for OpenAI", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-wait-line-"));
  const codex = startFakeChatGptOAuth({ revokeDelayMs: REVOKE_DELAY_MS });
  try {
    writeSeededChatGptLogin(home, codex.accessToken);
    await expectLogoutWaitLine(
      "logout codex",
      codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL),
      "revoking the Codex login at OpenAI (up to 15 s)...",
      "Signed out of Codex.",
    );
    expect(codex.revocations()).toHaveLength(1);
  } finally {
    codex.stop();
  }
}, 60_000);

/** Runs `fx <args>` in a terminal and returns its pane once fx exited 0. */
async function paneAfterExit(args: string, env: Record<string, string | undefined>): Promise<string> {
  const session = await startOnTerminal(args, env);
  try {
    await session.waitForText(`${FX_EXITED} `, 30_000);
    const pane = await session.capturePane();
    expect(pane).toContain(`${FX_EXITED} 0`);
    return pane;
  } finally {
    await session.kill();
  }
}

tmuxTest("fx logout codex on a terminal prints no wait line when it sends nothing", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-no-wait-line-"));
  const codex = startFakeChatGptOAuth();
  try {
    const env = codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL);
    const missing = await paneAfterExit("logout codex", env);
    expect(missing).toContain("No Codex login session found.");
    expect(missing).not.toContain("revoking the Codex login");

    writeSeededChatGptLogin(home, codex.accessToken);
    writeFileSync(join(home, ".fx", "chatgpt-auth.json"), "{invalid-json");
    const unreadable = await paneAfterExit("logout codex", env);
    expect(unreadable).toContain("Signed out of Codex.");
    expect(unreadable).not.toContain("revoking the Codex login");
    expect(unreadable).toContain(CODEX_REVOCATION_WARNING);
    expect(codex.revocations()).toHaveLength(0);
  } finally {
    codex.stop();
  }
}, 60_000);

tmuxTest("fx logout codex on a terminal shows the wait line before a failed revocation's warning", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-wait-line-failure-"));
  const codex = startFakeChatGptOAuth({ revokeStatus: 503 });
  // A port that was just listening and is now closed refuses the connection.
  const closed = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response(null) });
  const closedUrl = `http://127.0.0.1:${closed.port}/oauth/revoke`;
  closed.stop(true);
  try {
    for (const revokeUrl of [codex.env.FX_TEST_CHATGPT_REVOKE_URL, closedUrl]) {
      writeSeededChatGptLogin(home, codex.accessToken);
      const pane = await paneAfterExit("logout codex", codexLogoutEnv(home, revokeUrl));
      expect(pane).toContain("Signed out of Codex.");
      const wait = pane.indexOf("revoking the Codex login at OpenAI (up to 15 s)...");
      expect(wait, pane).toBeGreaterThanOrEqual(0);
      expect(wait).toBeLessThan(pane.indexOf(CODEX_REVOCATION_WARNING));
    }
    expect(codex.revocations()).toHaveLength(1);
  } finally {
    codex.stop();
  }
}, 60_000);

tmuxTest("fx logout grok on a terminal says it waits for xAI", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-logout-wait-line-"));
  const grok = startFakeGrokOAuth({ revokeDelayMs: REVOKE_DELAY_MS });
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    await expectLogoutWaitLine(
      "logout grok",
      {
        HOME: home,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_TEST_GROK_REVOKE_URL: grok.env.FX_TEST_GROK_REVOKE_URL,
      },
      "revoking the Grok login at xAI (up to 15 s)...",
      "Signed out of Grok.",
    );
    expect(grok.requests.filter((request) => request.path === "/oauth2/revoke")).toHaveLength(1);
  } finally {
    grok.stop();
  }
}, 60_000);

tmuxTest("fx logout on a terminal says it waits for the fx login's issuer", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-cli-logout-wait-line-"));
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
    revokeDelayMs: REVOKE_DELAY_MS,
  });
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  await expectLogoutWaitLine(
    "logout",
    {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
    },
    "revoking the fx login at Vercel (up to 45 s)...",
    "Signed out of fx.",
  );
}, 60_000);

test("Codex logout revokes the saved login at OpenAI", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-revoke-"));
  const codex = startFakeChatGptOAuth();
  try {
    writeSeededChatGptLogin(home, codex.accessToken);
    const authPath = join(home, ".fx", "chatgpt-auth.json");
    const result = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
    expect(result.stdout).toContain("Signed out of Codex.");
    expect(result.stderr).toBe("");
    expect(existsSync(authPath)).toBe(false);
    // OpenAI confirmed it, so nothing stays kept for a retry.
    expect(existsSync(join(home, ".fx", CODEX_PENDING_FILE))).toBe(false);
    expect(codex.revocations()).toEqual([{
      method: "POST",
      contentType: "application/x-www-form-urlencoded",
      authorization: null,
      form: { token: "chatgpt-refresh", token_type_hint: "refresh_token", client_id: CODEX_CLIENT_ID },
    }]);
  } finally {
    codex.stop();
  }
});

test("fx logout codex refuses a loopback revocation override with a CR LF, space, or DEL and sends it no request", async () => {
  const rows = [
    { label: "CR LF", path: "/oauth/revoke\r\nX-Injected: 1" },
    { label: "space", path: "/oauth/re voke" },
    { label: "DEL", path: "/oauth/re\x7fvoke" },
  ];
  const outcomes: Array<{
    row: string;
    timedOut: boolean;
    revocationNotConfirmed: boolean;
    requests: number;
    injectedHeader: boolean;
  }> = [];
  for (const row of rows) {
    const testHome = mkdtempSync(join(tmpdir(), "fx-codex-logout-revoke-endpoint-"));
    const listener = await startRawTcpListener();
    try {
      writeSeededChatGptLogin(testHome);
      const result = await runFx(["logout", "codex"], {
        env: codexLogoutEnv(testHome, `http://127.0.0.1:${listener.port}${row.path}`),
        timeoutMs: TIMEOUT,
      });
      outcomes.push({
        row: row.label,
        timedOut: result.timedOut,
        revocationNotConfirmed: result.stderr.includes(CODEX_REVOCATION_WARNING),
        requests: listener.connections(),
        injectedHeader: listener.received().includes("X-Injected"),
      });
    } finally {
      listener.stop();
      rmSync(testHome, { recursive: true, force: true });
    }
  }
  expect(outcomes).toEqual(rows.map((row) => ({
    row: row.label,
    timedOut: false,
    revocationNotConfirmed: true,
    requests: 0,
    injectedHeader: false,
  })));
}, TIMEOUT);

test("Codex logout keeps a sign-out OpenAI refuses and finishes it at the next logout", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-retry-"));
  const refusing = startFakeChatGptOAuth({ revokeStatus: 503 });
  const working = startFakeChatGptOAuth();
  try {
    writeSeededChatGptLogin(home, refusing.accessToken);
    const pendingPath = join(home, ".fx", CODEX_PENDING_FILE);
    const first = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, refusing.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(first.code, `stdout: ${first.stdout}\nstderr: ${first.stderr}`).toBe(0);
    expect(first.stdout).toContain("Signed out of Codex.");
    expect(first.stderr).toContain(`${CODEX_REVOCATION_WARNING}; ${RETRY_LATER}`);
    expect(first.stderr).not.toContain("chatgpt-refresh");
    expect(statSync(pendingPath).mode & 0o777).toBe(0o600);

    const second = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, working.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
    expect(second.stdout).toContain("No Codex login session found.");
    expect(second.stderr).toBe("");
    expect(working.revocations()).toEqual([{
      method: "POST",
      contentType: "application/x-www-form-urlencoded",
      authorization: null,
      form: { token: "chatgpt-refresh", token_type_hint: "refresh_token", client_id: CODEX_CLIENT_ID },
    }]);
    expect(existsSync(pendingPath)).toBe(false);
  } finally {
    refusing.stop();
    working.stop();
  }
});

test("Grok logout keeps a sign-out xAI refuses and finishes it at the next logout", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-logout-retry-"));
  const refusing = startFakeGrokOAuth({ revokeStatus: 503 });
  const working = startFakeGrokOAuth();
  try {
    writeSeededGrokLogin(home, refusing.initialAccessToken);
    const pendingPath = join(home, ".fx", "grok-revocations.json");
    const env = (revokeUrl: string) => ({
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_GROK_REVOKE_URL: revokeUrl,
    });
    const first = await runFx(["logout", "grok"], { env: env(refusing.env.FX_TEST_GROK_REVOKE_URL), timeoutMs: TIMEOUT });
    expect(first.code, `stdout: ${first.stdout}\nstderr: ${first.stderr}`).toBe(0);
    expect(first.stdout).toContain("Signed out of Grok.");
    expect(first.stderr).toContain(
      `fx logout: local Grok session removed, but remote revocation could not be confirmed; ${RETRY_LATER}`,
    );
    expect(statSync(pendingPath).mode & 0o777).toBe(0o600);

    const second = await runFx(["logout", "grok"], { env: env(working.env.FX_TEST_GROK_REVOKE_URL), timeoutMs: TIMEOUT });
    expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
    expect(second.stdout).toContain("No Grok login session found.");
    expect(second.stderr).toBe("");
    const revoked = working.requests.filter((request) => request.path === "/oauth2/revoke");
    expect(revoked.map((request) => new URLSearchParams(request.body ?? "").get("token"))).toEqual(["grok-refresh"]);
    const grokRevokeForms = [...refusing.requests, ...working.requests]
      .filter((request) => request.path === "/oauth2/revoke")
      .map((request) => Object.fromEntries(new URLSearchParams(request.body ?? "")));
    expect(grokRevokeForms).toEqual([
      { token: "grok-refresh", client_id: "b1a00492-073a-47ea-816f-4c329264a828" },
      { token: "grok-refresh", client_id: "b1a00492-073a-47ea-816f-4c329264a828" },
    ]);
    expect(existsSync(pendingPath)).toBe(false);
  } finally {
    refusing.stop();
    working.stop();
  }
});

test("fx logout keeps a sign-out Vercel refuses and finishes it at the next logout", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-cli-logout-retry-"));
  let refuse = true;
  const forms: Array<Record<string, string>> = [];
  const revoker = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      forms.push(Object.fromEntries(new URLSearchParams(await request.text())));
      return new Response(null, { status: refuse ? 503 : 200 });
    },
  });
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, `http://127.0.0.1:${revoker.port}/revoke`);
  try {
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);
    const pendingPath = join(home, ".fx", "auth-revocations.json");
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
    };
    const first = await runFx(["logout"], { env, timeoutMs: TIMEOUT });
    expect(first.code, `stdout: ${first.stdout}\nstderr: ${first.stderr}`).toBe(0);
    expect(first.stdout).toContain("Signed out of fx.");
    expect(first.stderr).toContain(`Warning: signed out locally, but the remote session could not be revoked. ${RETRY_LATER}.`);
    expect(first.stderr).not.toContain("seeded-refresh-token");
    expect(statSync(pendingPath).mode & 0o777).toBe(0o600);

    refuse = false;
    forms.length = 0;
    const second = await runFx(["logout"], { env, timeoutMs: TIMEOUT });
    expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
    expect(second.stdout).toContain("No fx login session found.");
    expect(second.stderr).toBe("");
    expect(forms.map((form) => `${form.token_type_hint}:${form.token}`).sort()).toEqual([
      `access_token:${LOGIN_TOKEN}`,
      "refresh_token:seeded-refresh-token",
    ]);
    expect(existsSync(pendingPath)).toBe(false);
  } finally {
    revoker.stop(true);
  }
});

test("fx login codex revokes the Codex sign-outs that earlier logouts kept", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-login-retry-"));
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, [
    { saved_at_ms: Date.now() - 60_000, refresh_token: "earlier-codex-refresh" },
  ]);
  const login = await runCodexLoginWithBrowser({
    HOME: home,
    AI_GATEWAY_API_KEY: ENV_TOKEN,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    ...chatgptOauth.env,
  });
  expect(login.code, `stdout: ${login.stdout}\nstderr: ${login.stderr}`).toBe(0);
  expect(login.stdout).toContain("Signed in with Codex.");
  expect(login.stderr).toBe("");
  expect(chatgptOauth.revocations().map((revocation) => revocation.form.token)).toEqual(["earlier-codex-refresh"]);
  expect(existsSync(pending)).toBe(false);
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(true);
});

test("fx provider codex sends the Codex sign-outs that earlier logouts kept before it signs in", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-provider-retry-"));
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, [
    { saved_at_ms: Date.now() - 60_000, refresh_token: "earlier-codex-refresh" },
  ]);
  const selected = await runCodexLoginWithBrowser({
    HOME: home,
    AI_GATEWAY_API_KEY: ENV_TOKEN,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    ...chatgptOauth.env,
  }, ["provider", "codex"]);
  expect(selected.code, `stdout: ${selected.stdout}\nstderr: ${selected.stderr}`).toBe(0);
  expect(selected.stderr).toBe("");
  expect(chatgptOauth.revocations().map((revocation) => revocation.form.token)).toEqual(["earlier-codex-refresh"]);
  // The revocation went before the sign-in page was opened.
  const paths = chatgptOauth.requests.map((request) => request.path);
  expect(paths).toContain("/oauth/authorize");
  expect(paths.indexOf("/oauth/revoke")).toBeLessThan(paths.indexOf("/oauth/authorize"));
  expect(existsSync(pending)).toBe(false);
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(true);
});

test("fx provider grok sends the Grok sign-outs that earlier logouts kept before it signs in", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-provider-retry-"));
  gateway = startFakeGateway([]);
  const grok = startFakeGrokOAuth();
  try {
    const pending = writeKeptSignOuts(home, "grok-revocations.json", [
      // The fake xAI confirms only the refresh tokens it issued; the new login gets "grok-refresh".
      { saved_at_ms: Date.now() - 60_000, refresh_token: "grok-refresh-next" },
    ]);
    const selected = await runGrokLoginWithBrowser({
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...grok.env,
    }, undefined, ["provider", "grok"]);
    expect(selected.code, `stdout: ${selected.stdout}\nstderr: ${selected.stderr}`).toBe(0);
    expect(selected.stderr).toBe("");
    const revoked = grok.requests.filter((request) => request.path === "/oauth2/revoke");
    expect(revoked.map((request) => new URLSearchParams(request.body ?? "").get("token"))).toEqual(["grok-refresh-next"]);
    // The revocation went before the sign-in page was opened.
    const paths = grok.requests.map((request) => request.path);
    expect(paths).toContain("/oauth2/authorize");
    expect(paths.indexOf("/oauth2/revoke")).toBeLessThan(paths.indexOf("/oauth2/authorize"));
    expect(existsSync(pending) ? readFileSync(pending, "utf8") : null).toBeNull();
    expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
  } finally {
    grok.stop();
  }
});

// Before, `fx provider codex|grok` sent the kept sign-outs only before it
// signed in: one refused then stayed kept after a sign-in that worked, while
// `fx login` sends them again once it signed in.
test("fx provider codex sends a kept sign-out refused before the sign-in again once it signed in", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-provider-retry-after-"));
  gateway = startFakeGateway([]);
  // OpenAI refuses revocations until the sign-in page opens.
  const codex: ReturnType<typeof startFakeChatGptOAuth> = startFakeChatGptOAuth({
    get revokeStatus() {
      return codex.requests.some((request) => request.path === "/oauth/authorize") ? 200 : 503;
    },
  });
  chatgptOauth = codex;
  const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, [
    { saved_at_ms: Date.now() - 60_000, refresh_token: "earlier-codex-refresh" },
  ]);
  const selected = await runCodexLoginWithBrowser({
    HOME: home,
    AI_GATEWAY_API_KEY: ENV_TOKEN,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    ...codex.env,
  }, ["provider", "codex"]);
  expect(selected.code, `stdout: ${selected.stdout}\nstderr: ${selected.stderr}`).toBe(0);
  expect(selected.stdout).toContain("Signed in with Codex.");
  expect(selected.stderr).toBe("");
  expect(codex.revocations().map((revocation) => revocation.form.token)).toEqual(["earlier-codex-refresh", "earlier-codex-refresh"]);
  // Refused before the sign-in page, and sent again after it.
  const paths = codex.requests.map((request) => request.path);
  expect(paths.indexOf("/oauth/revoke")).toBeLessThan(paths.indexOf("/oauth/authorize"));
  expect(paths.lastIndexOf("/oauth/revoke")).toBeGreaterThan(paths.indexOf("/oauth/authorize"));
  expect(existsSync(pending) ? readFileSync(pending, "utf8") : null).toBeNull();
  expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(true);
});

test("fx provider grok sends a kept sign-out refused before the sign-in again once it signed in", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-provider-retry-after-"));
  gateway = startFakeGateway([]);
  // xAI refuses revocations until the sign-in page opens.
  const grok: ReturnType<typeof startFakeGrokOAuth> = startFakeGrokOAuth({
    get revokeStatus() {
      return grok.requests.some((request) => request.path === "/oauth2/authorize") ? 200 : 503;
    },
  });
  try {
    const pending = writeKeptSignOuts(home, "grok-revocations.json", [
      // The fake xAI confirms only the refresh tokens it issued; the new login gets "grok-refresh".
      { saved_at_ms: Date.now() - 60_000, refresh_token: "grok-refresh-next" },
    ]);
    const selected = await runGrokLoginWithBrowser({
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...grok.env,
    }, undefined, ["provider", "grok"]);
    expect(selected.code, `stdout: ${selected.stdout}\nstderr: ${selected.stderr}`).toBe(0);
    expect(selected.stdout).toContain("Signed in with Grok.");
    expect(selected.stderr).toBe("");
    const revoked = grok.requests.filter((request) => request.path === "/oauth2/revoke");
    expect(revoked.map((request) => new URLSearchParams(request.body ?? "").get("token"))).toEqual(["grok-refresh-next", "grok-refresh-next"]);
    // Refused before the sign-in page, and sent again after it.
    const paths = grok.requests.map((request) => request.path);
    expect(paths.indexOf("/oauth2/revoke")).toBeLessThan(paths.indexOf("/oauth2/authorize"));
    expect(paths.lastIndexOf("/oauth2/revoke")).toBeGreaterThan(paths.indexOf("/oauth2/authorize"));
    expect(existsSync(pending) ? readFileSync(pending, "utf8") : null).toBeNull();
    expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
  } finally {
    grok.stop();
  }
});

test("a kept sign-out older than 30 days is dropped without a request", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-kept-expired-"));
  const codex = startFakeChatGptOAuth();
  try {
    const dayMs = 24 * 60 * 60 * 1000;
    const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, [
      { saved_at_ms: Date.now() - 31 * dayMs, refresh_token: "expired-codex-refresh" },
    ]);
    const result = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("No Codex login session found.");
    expect(result.stderr).toBe("");
    expect(codex.requests).toHaveLength(0);
    expect(existsSync(pending)).toBe(false);
  } finally {
    codex.stop();
  }
});

test("a kept Codex record fx cannot read is reported once, at the next logout", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-kept-unreadable-"));
  const codex = startFakeChatGptOAuth();
  try {
    const pending = writeKeptSignOuts(home, CODEX_PENDING_FILE, []);
    writeFileSync(pending, "{\"version\":1,\"entries\":[{\"saved_at_ms\":1,\"refr");
    const env = codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL);
    const first = await runFx(["logout", "codex"], { env, timeoutMs: TIMEOUT });
    expect(first.code, first.stderr).toBe(0);
    expect(first.stdout).toContain("No Codex login session found.");
    // The record held at least one sign-out that fx can no longer revoke.
    expect(first.stderr).toBe(
      "fx: 1 earlier Codex sign-out was dropped before fx could revoke it; it may stay active until it expires.\n",
    );
    expect(codex.requests).toHaveLength(0);
    expect(existsSync(pending)).toBe(false);

    // Said once: the next logout has nothing dropped to report.
    const second = await runFx(["logout", "codex"], { env, timeoutMs: TIMEOUT });
    expect(second.code, second.stderr).toBe(0);
    expect(second.stdout).toContain("No Codex login session found.");
    expect(second.stderr).toBe("");
  } finally {
    codex.stop();
  }
});

test("Codex logout promises no retry when it cannot keep the token", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-not-kept-"));
  const codex = startFakeChatGptOAuth({ revokeStatus: 503 });
  try {
    writeSeededChatGptLogin(home, codex.accessToken);
    // A folder where the record belongs: nothing can be kept there.
    mkdirSync(join(home, ".fx", CODEX_PENDING_FILE));
    const result = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("Signed out of Codex.");
    expect(result.stderr).toContain(CODEX_REVOCATION_WARNING);
    expect(result.stderr).not.toContain(RETRY_LATER);
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
    expect(statSync(join(home, ".fx", CODEX_PENDING_FILE)).isDirectory()).toBe(true);
  } finally {
    codex.stop();
  }
});

test("a Codex sign-out stays kept when fx is killed while OpenAI has not answered", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-killed-"));
  const silent = startFakeChatGptOAuth({ revokeDelayMs: 40_000 });
  const working = startFakeChatGptOAuth();
  try {
    writeSeededChatGptLogin(home, silent.accessToken);
    const childEnv: NodeJS.ProcessEnv = fxChildEnv({ FX_SOUND: "0" });
    for (const [key, value] of Object.entries(codexLogoutEnv(home, silent.env.FX_TEST_CHATGPT_REVOKE_URL))) {
      if (value === undefined) delete childEnv[key];
      else childEnv[key] = value;
    }
    const proc = spawnFx(["logout", "codex"], { cwd: REPO_ROOT, env: childEnv, stdio: ["ignore", "pipe", "pipe"] });
    const exited = new Promise<void>((resolve) => proc.once("close", () => resolve()));
    const deadline = Date.now() + TIMEOUT;
    while (silent.revocations().length < 1) {
      if (Date.now() > deadline) throw new Error("fx never sent the revocation");
      await Bun.sleep(20);
    }
    proc.kill("SIGKILL");
    await exited;
    const pendingPath = join(home, ".fx", CODEX_PENDING_FILE);
    expect(statSync(pendingPath).mode & 0o777).toBe(0o600);
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);

    const next = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, working.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(next.code, next.stderr).toBe(0);
    expect(next.stderr).toBe("");
    expect(working.revocations().map((revocation) => revocation.form.token)).toEqual(["chatgpt-refresh"]);
    expect(existsSync(pendingPath)).toBe(false);
  } finally {
    silent.stop();
    working.stop();
  }
}, 60_000);

for (const failure of ["is refused with 503", "can't connect", "gets no answer"] as const) {
  test(`Codex logout removes the local login when its revocation ${failure}`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-codex-logout-revoke-failure-"));
    const codex = startFakeChatGptOAuth(
      failure === "is refused with 503" ? { revokeStatus: 503 } :
        failure === "gets no answer" ? { revokeDelayMs: 40_000 } : {},
    );
    // A port that was just listening and is now closed refuses the connection.
    const closed = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response(null) });
    const closedUrl = `http://127.0.0.1:${closed.port}/oauth/revoke`;
    closed.stop(true);
    try {
      writeSeededChatGptLogin(home, codex.accessToken);
      const authPath = join(home, ".fx", "chatgpt-auth.json");
      const started = Date.now();
      const result = await runFx(["logout", "codex"], {
        env: codexLogoutEnv(home, failure === "can't connect" ? closedUrl : codex.env.FX_TEST_CHATGPT_REVOKE_URL),
        timeoutMs: 40_000,
      });
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("Signed out of Codex.");
      expect(result.stderr).toContain(CODEX_REVOCATION_WARNING);
      expect(result.stderr).not.toContain("chatgpt-refresh");
      expect(existsSync(authPath)).toBe(false);
      // The OAuth transport gives a request without its own deadline 15 s.
      expect(Date.now() - started).toBeLessThan(30_000);
      expect(codex.revocations()).toHaveLength(failure === "can't connect" ? 0 : 1);
    } finally {
      codex.stop();
    }
  }, 60_000);
}

test("Codex logout removes an unreadable saved login without sending it", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-unreadable-"));
  const codex = startFakeChatGptOAuth();
  try {
    const authPath = join(home, ".fx", "chatgpt-auth.json");
    for (const failure of ["malformed", "unsafe"]) {
      writeSeededChatGptLogin(home, codex.accessToken);
      if (failure === "malformed") writeFileSync(authPath, "{invalid-json");
      else chmodSync(authPath, 0o644);

      const result = await runFx(["logout", "codex"], {
        env: codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL),
        timeoutMs: TIMEOUT,
      });
      expect(result.code, result.stderr).toBe(0);
      expect(result.stdout).toContain("Signed out of Codex.");
      expect(result.stderr).toContain(CODEX_REVOCATION_WARNING);
      // There was no token to keep, so the warning promises no retry.
      expect(result.stderr).not.toContain(RETRY_LATER);
      expect(existsSync(join(home, ".fx", CODEX_PENDING_FILE))).toBe(false);
      expect(existsSync(authPath)).toBe(false);
      expect(codex.revocations()).toHaveLength(0);
      expect(result.stderr).not.toContain(codex.accessToken);
    }
  } finally {
    codex.stop();
  }
});

test("Codex logout without a saved login sends nothing", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-missing-"));
  const codex = startFakeChatGptOAuth();
  try {
    const result = await runFx(["logout", "codex"], {
      env: codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL),
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("No Codex login session found.");
    expect(result.stderr).toBe("");
    expect(codex.requests).toHaveLength(0);
  } finally {
    codex.stop();
  }
});

test("Codex logouts started together revoke the login once", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-codex-logout-together-"));
  const codex = startFakeChatGptOAuth({ revokeDelayMs: 200 });
  try {
    writeSeededChatGptLogin(home, codex.accessToken);
    const env = codexLogoutEnv(home, codex.env.FX_TEST_CHATGPT_REVOKE_URL);
    const results = await Promise.all(
      Array.from({ length: 4 }, () => runFx(["logout", "codex"], { env, timeoutMs: TIMEOUT })),
    );
    for (const result of results) {
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stderr).toBe("");
    }
    expect(results.filter((result) => result.stdout.includes("Signed out of Codex."))).toHaveLength(1);
    expect(results.filter((result) => result.stdout.includes("No Codex login session found."))).toHaveLength(3);
    expect(codex.revocations()).toHaveLength(1);
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
  } finally {
    codex.stop();
  }
});

test("Grok 401 replay refuses a different account before the second provider send", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-account-mismatch-"));
  gateway = startFakeGateway([]);
  const grok = startFakeGrokOAuth({ unauthorizedResponses: 1, userinfoSub: "acct_other" });
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
      { mode: 0o600 },
    );
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...grok.env,
    };
    const ask = await runFx(["ask", "--json", "--auto", "--no-save", "Answer."], {
      env,
      timeoutMs: TIMEOUT,
    });
    expect(ask.code).toBe(1);
    expect(grok.requests.filter((request) => request.path === "/v1/responses")).toHaveLength(1);
    expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(false);
    for (const request of [...gateway.requests, ...gateway.modelRequests]) {
      expect(request.headers.get("authorization")).not.toContain("grok-");
    }
  } finally {
    grok.stop();
  }
});

test("Grok CLI sends verified images directly without advertising the vision fallback", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-grok-native-image-"));
  gateway = startFakeGateway([]);
  const grok = startFakeGrokOAuth();
  try {
    writeSeededGrokLogin(home, grok.initialAccessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
      { mode: 0o600 },
    );
    const imagePath = join(home, "attachment.png");
    const image = solidPng(2, 2);
    writeFileSync(imagePath, image);
    const ask = await runFx([
      "ask",
      "--json",
      "--auto",
      "--no-save",
      "--image",
      imagePath,
      "Describe the image.",
    ], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        ...grok.env,
      },
      timeoutMs: TIMEOUT,
    });
    expect(ask.code, `stdout: ${ask.stdout}\nstderr: ${ask.stderr}`).toBe(0);
    const responses = grok.requests.filter((request) => request.path === "/v1/responses");
    expect(responses).toHaveLength(1);
    expect(responses[0]!.body).toContain('"type":"input_image"');
    expect(responses[0]!.body).toContain(`data:image/png;base64,${image.toString("base64")}`);
    expect(responses[0]!.body).not.toContain('"name":"vision"');
    expect(gateway.requests).toHaveLength(0);
  } finally {
    grok.stop();
  }
});

tmuxTest(
  "interactive Grok login activates Grok and setup round-trips without reauthentication",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-tui-switch-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_AFTER_GROK")]);
    const grok = startFakeGrokOAuth();
    try {
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        FX_MODEL: undefined,
        ...grok.env,
      });
      await session.waitForText("auto ·", TIMEOUT);

      await session.sendText("/login");
      await session.waitForPane(
        (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
        TIMEOUT,
      );
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      const collapsed = await session.waitForPane(
        (pane) =>
          pane.includes("Authorize with Grok") &&
          pane.includes("Browser didn't return? press tab to enter a code") &&
          pane.includes("enter reopens browser · tab enters code · esc cancels"),
        TIMEOUT,
      );
      expect(collapsed).toMatch(/^Sign in with Grok\s+Waiting for authorization…$/m);
      expect(collapsed).toMatch(/^  Open\s+Authorize with Grok$/m);
      expect(collapsed).not.toContain("Paste or type the code");
      expect(collapsed).not.toContain(`${grok.baseUrl}/oauth2/authorize?`);
      await completeDisplayedGrokLogin(session, grok);
      await session.waitForText("Switched to Grok subscription with grok-4.20.", TIMEOUT);
      await session.sendText("Answer from Grok.");
      await session.waitForText("GROK_DIRECT_RESPONSE", TIMEOUT);

      const tokenCallsAfterLogin = grok.tokenCalls();
      await selectEnvKeyCredential(session);
      await session.waitForText("Switched to Vercel AI Gateway", TIMEOUT);
      const grokSwitches = await scrollbackCount(session, "Switched to Grok subscription with grok-4.20.");
      await openProviderPicker(session);
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await waitForNewScrollbackText(session, "Switched to Grok subscription with grok-4.20.", grokSwitches);
      await session.sendText("/model");
      const grokCatalog = await session.waitForPane(
        (pane) => /^Models\s/m.test(pane) && pane.includes("grok-4.20"),
        TIMEOUT,
      );
      expect(grokCatalog).toContain("< All >");
      for (const vendor of ["Anthropic", "OpenAI", "xAI", "Z.AI", "Others"]) {
        expect(grokCatalog).not.toContain(vendor);
      }
      await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);
      const settingsPath = join(home, ".fx", "settings.json");
      const persistenceDeadline = Date.now() + TIMEOUT;
      let saved: { provider: string; models: { grok: string } } | undefined;
      while (Date.now() < persistenceDeadline) {
        saved = JSON.parse(readFileSync(settingsPath, "utf8")) as {
          provider: string;
          models: { grok: string };
        };
        if (saved.provider === "grok") break;
        await Bun.sleep(25);
      }
      expect(saved).toBeDefined();
      expect(grok.tokenCalls()).toBe(tokenCallsAfterLogin);
      expect(saved!.provider).toBe("grok");
      expect(saved!.models.grok).toBe("grok-4.20");
      const responses = grok.requests.filter((request) => request.path === "/v1/responses");
      expect(responses).toHaveLength(1);
      expect(responses[0]!.conversationId).toBeTruthy();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "interactive Grok login auto-expands for a bracketed-paste authorization code",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-tui-code-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth();
    try {
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        FX_MODEL: undefined,
        ...grok.env,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/login");
      await session.waitForPane(
        (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
        TIMEOUT,
      );
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Browser didn't return? press tab to enter a code", TIMEOUT);
      await session.pasteText("grok-code");
      await session.waitForPane(
        (pane) => pane.includes("•••••••••") && pane.includes("enter submits"),
        TIMEOUT,
      );
      const expanded = await session.capturePane();
      expect(expanded).toMatch(/^  Open\s+Authorize with Grok\n\s*\n  Paste the code shown by xAI$/m);
      await session.resizeWindow(80, 5);
      const compactEntry = await session.waitForPane(
        (pane) =>
          pane.includes("•••••••••") &&
          pane.includes("enter submits") &&
          pane.includes("esc cancels"),
        TIMEOUT,
      );
      expect(compactEntry).not.toContain("Paste the code shown by xAI");
      await session.sendKeys("Tab");
      const collapsedWithDraft = await session.waitForText("tab enters code", TIMEOUT);
      expect(collapsedWithDraft).not.toContain("•••••••••");
      await session.sendKeys("Tab");
      await session.waitForPane(
        (pane) => pane.includes("•••••••••") && pane.includes("enter submits"),
        TIMEOUT,
      );
      await session.sendKeys("Enter");
      await session.waitForText("Switched to Grok subscription with grok-4.20.", TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("grok-code");
      expect(grok.tokenCalls()).toBe(1);
      expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "Grok model selection uses provider-advertised context and effort metadata",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-effort-selection-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth();
    try {
      writeSeededGrokLogin(home, grok.initialAccessToken);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "grok", grok_model: "grok-4.20", status_line: { context: true } }) + "\n",
        { mode: 0o600 },
      );
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        FX_MODEL: undefined,
        ...grok.env,
      });
      await session.waitForComposer(TIMEOUT);
      const catalogDeadline = Date.now() + TIMEOUT;
      while (!grok.requests.some((request) => request.path === "/v1/language-models")) {
        if (Date.now() >= catalogDeadline) throw new Error("Grok catalog did not load");
        await Bun.sleep(25);
      }
      await session.sendText("/model grok-4.6 xhigh normal");
      await session.waitForText("Switched to grok-4.6", TIMEOUT);
      await session.sendText("Use the selected effort.");
      await session.waitForText("GROK_DIRECT_RESPONSE", TIMEOUT);

      const response = grok.requests.find((request) => request.path === "/v1/responses");
      expect(response).toBeDefined();
      const body = JSON.parse(response!.body ?? "{}") as {
        model?: string;
        reasoning?: { effort?: string };
      };
      expect(body.model).toBe("grok-4.6");
      expect(body.reasoning?.effort).toBe("xhigh");
      expect(await session.capturePane()).toContain("/500k");
      expect(readFileSync(join(home, ".fx", "settings.json"), "utf8")).toContain('"effort":"xhigh"');
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "fx --provider grok overrides the configured provider for the launch",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-launch-provider-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth();
    try {
      writeSeededGrokLogin(home, grok.initialAccessToken);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "gateway", models: { grok: "grok-4.20" } }) + "\n",
        { mode: 0o600 },
      );
      session = await startFx(
        home,
        stderrPath,
        gateway,
        undefined,
        undefined,
        { FX_MODEL: undefined, ...grok.env },
        undefined,
        undefined,
        ["--provider", "grok"],
      );
      await session.waitForComposer(TIMEOUT);
      await session.sendText("PROVIDER_FLAG_PROBE");
      await session.waitForText("GROK_DIRECT_RESPONSE", TIMEOUT);

      const grokResponse = grok.requests.find((request) => request.path === "/v1/responses");
      expect(grokResponse).toBeDefined();
      expect(gateway.requests.filter((request) => request.path.includes("responses"))).toHaveLength(0);
      expect(JSON.parse(grokResponse!.body ?? "{}")).toMatchObject({ model: "grok-4.20" });
      // The flag stays launch-scoped: the configured provider is untouched.
      expect(readFileSync(join(home, ".fx", "settings.json"), "utf8")).toContain('"provider":"gateway"');
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

tmuxTest(
  "Grok resource exhaustion stays on-provider and leaves later input usable",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-resource-recovery-"));
    stderrPath = join(home, "stderr.log");
    gateway = startFakeGateway([]);
    const grok = startFakeGrokResourceRecovery();
    try {
      writeSeededGrokLogin(home, grok.accessToken, "acct_resource_limit");
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
        { mode: 0o600 },
      );
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        FX_MODEL: undefined,
        FX_TEST_XAI_GROK_RESPONSES_URL: grok.responsesUrl,
        FX_TEST_XAI_GROK_MODELS_URL: grok.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: grok.modalitiesUrl,
      });
      await session.waitForComposer(TIMEOUT);
      const failureVisible = session.waitForText("Request failed: reply too large to read", TIMEOUT);
      await session.sendText("Recover from a bounded Grok response.");
      await failureVisible;
      await session.sendText("Accept another prompt after recovery.");
      await session.waitForReplyAndTurnEnd("GROK_LIMIT_RECOVERED", TIMEOUT);
      await session.sendText("Accept one more prompt after recovery.");
      await session.waitForText("GROK_AFTER_LIMIT_OK", TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Request failed: reply too large to read");
      expect(scrollback).not.toContain("XaiGrokSseEventTooLarge");
      expect(grok.bodies).toHaveLength(3);
      expect(gateway.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      grok.stop();
    }
  },
  60_000,
);

for (const scenario of ["replace", "conflict", "invalid-index"] as const) {
  test("direct Responses final records " + scenario, async () => {
    const conflict = scenario !== "replace";
    for (const provider of ["codex", "grok"] as const) {
      const profile = mkdtempSync(join(tmpdir(), "fx-" + provider + "-final-record-"));
      const testGateway = startFakeGateway([]);
      const completed = { type: "response.completed", response: { status: "completed" } };
      const item = (id: string, path: string) => ({
        type: "function_call", id: "fc_" + id, call_id: id, name: "write_file",
        arguments: JSON.stringify({ path, content: "saved" }),
      });
      const prior = item("prior", "prior.txt");
      const pending = item("pending", "preview.txt");
      const sibling = item("sibling", "sibling.txt");
      const final = item("pending", "final.txt");
      const responses: Response[] = [];
      if (conflict) responses.push(fakeGatewaySse([
        { type: "response.output_item.added", output_index: 0, item: { ...prior, arguments: "" } },
        { type: "response.function_call_arguments.done", output_index: 0, arguments: prior.arguments },
        { type: "response.output_item.done", output_index: 0, item: prior },
        completed,
      ]));
      const events: object[] = [
        { type: "response.output_item.added", output_index: 0, item: { ...pending, arguments: "" } },
        { type: "response.function_call_arguments.delta", output_index: 0, item_id: pending.id, delta: pending.arguments },
      ];
      if (conflict) events.push(
        { type: "response.function_call_arguments.done", output_index: 0, arguments: pending.arguments },
        { type: "response.output_item.added", output_index: 1, item: { ...sibling, arguments: "" } },
        { type: "response.function_call_arguments.done", output_index: 1, arguments: sibling.arguments },
      );
      events.push(
        { type: "response.output_item.done", output_index: scenario === "invalid-index" ? "0" : 0, item: final },
        scenario === "invalid-index" ? completed : { type: "response.completed", response: { status: "completed", output: conflict ? [final, sibling] : [final] } },
      );
      responses.push(fakeGatewaySse(events), fakeGatewaySse([
        { type: "response.output_text.delta", delta: "FINAL_RECORD_OK" }, completed,
      ]));
      const model = "fixture-model";
      const direct = provider === "codex" ? startFakeCodexToolLoop({ responses, model }) : startFakeGrokToolLoop({ responses, model });
      try {
        if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
        else writeSeededGrokLogin(profile, direct.accessToken);
        writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
        const env = {
          HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: testGateway.baseUrl,
          FX_TEST_GATEWAY_MODELS_URL: testGateway.baseUrl + "/coding-agent/v1/models",
          FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl,
          FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
          FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl,
          FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
          FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
        };
        const result = await runFx(["ask", "--json", "--auto", "Create the requested files containing saved."], { cwd: profile, env, timeoutMs: TIMEOUT });
        expect(result.code, provider + ": " + result.stdout + "\n" + result.stderr).toBe(conflict ? 1 : 0);
        expect(result.signal).toBeNull();
        expect(direct.bodies).toHaveLength(2);
        expect(existsSync(join(profile, "preview.txt"))).toBe(false);
        expect(existsSync(join(profile, "sibling.txt"))).toBe(false);
        expect(existsSync(join(profile, "prior.txt"))).toBe(conflict);
        expect(existsSync(join(profile, "final.txt"))).toBe(!conflict);
        expect(readFileSync(join(profile, conflict ? "prior.txt" : "final.txt"), "utf8")).toBe("saved");
        const resultJson = JSON.parse(result.stdout);
        if (conflict) expect(resultJson.error).toBe(scenario === "invalid-index" ? (provider === "codex" ? "InvalidOpenAICodexSseEvent" : "InvalidXaiGrokSseEvent") : "ResponsesToolCallConflict");
        else {
          expect(resultJson.output).toBe("FINAL_RECORD_OK");
          expect(result.stderr).toBe("Writing final.txt\n");
        }
        const detail = await runFx(["session", "--json", "--id", resultJson.session_id], { cwd: profile, env });
        expect(detail.code).toBe(0);
        const history = JSON.parse(detail.stdout).history;
        expect(history).toHaveLength(1);
        const steps = history[0].execution.tool_steps;
        expect(steps).toHaveLength(1);
        expect(steps[0].tool_calls).toHaveLength(1);
        expect(steps[0].tool_calls[0].id).toBe(conflict ? "prior" : "pending");
        expect(steps[0].tool_calls[0].arguments_json).toBe(conflict ? prior.arguments : final.arguments);
        if (conflict) {
          const resumed = await runFx(["ask", "--json", "--auto", "--resume", resultJson.session_id, "Report the completed work without writing more files."], { cwd: profile, env, timeoutMs: TIMEOUT });
          expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
          expect(resumed.stderr).toBe("");
          expect(JSON.parse(resumed.stdout).output).toBe("FINAL_RECORD_OK");
          expect(direct.bodies).toHaveLength(3);
          const input = JSON.parse(direct.bodies[2]).input;
          expect(input.filter((entry: { type?: string }) => entry.type === "function_call").map((entry: { call_id: string }) => entry.call_id)).toEqual(["prior"]);
          expect(input.filter((entry: { type?: string }) => entry.type === "function_call_output").map((entry: { call_id: string }) => entry.call_id)).toEqual(["prior"]);
        }
        expect(testGateway.requests).toHaveLength(0);
      } finally {
        direct.stop(); testGateway.stop();
        rmSync(profile, { recursive: true, force: true });
      }
    }
  }, 60_000);
}

test("native assistant messages keep their boundaries and phases through tools and resume", async () => {
  for (const provider of ["codex", "grok"] as const) {
    const profile = mkdtempSync(join(tmpdir(), "fx-message-replay-"));
    const testGateway = startFakeGateway([]);
    const model = "fixture-model";
    const message = (id: string, phase: string, text: string) => ({ type: "message", id, role: "assistant", status: "completed", phase, content: [{ type: "output_text", text, annotations: [] }] });
    const progress = message("msg_progress", "commentary", "Checking the file.");
    const progressTwo = message("msg_progress_two", "commentary", "Reading its contents.");
    const answer = message("msg_answer", "final_answer", "The value is 42.");
    const reasoning = { type: "reasoning", id: "rs_messages", summary: [], encrypted_content: "MESSAGE_REPLAY_CONTEXT" };
    const call = { type: "function_call", id: "fc_messages", call_id: "call_messages", name: "read_file", arguments: JSON.stringify({ path: "notes.txt" }) };
    const responses = [fakeGatewaySse([
      { type: "response.output_item.added", output_index: 0, item: { ...progress, content: [] } },
      { type: "response.output_text.delta", output_index: 0, content_index: 0, item_id: progress.id, delta: "Checking " },
      { type: "response.output_text.delta", output_index: 0, content_index: 0, item_id: progress.id, delta: "the file." },
      { type: "response.output_item.done", output_index: 0, item: progress },
      { type: "response.output_item.added", output_index: 3, item: { ...call, arguments: "" } },
      { type: "response.completed", response: { status: "completed", output: [progress, reasoning, progressTwo, call] } },
    ]), fakeGatewaySse([
      { type: "response.completed", response: { status: "completed", output: [message("msg_result", "commentary", "Read complete."), answer] } },
    ]), fakeGatewaySse([
      { type: "response.completed", response: { status: "completed", output: [message("msg_resume", "final_answer", "Still 42.")] } },
    ])];
    const direct = provider === "codex" ? startFakeCodexToolLoop({ responses, model }) : startFakeGrokToolLoop({ responses, model });
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
      else writeSeededGrokLogin(profile, direct.accessToken);
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
      writeFileSync(join(profile, "notes.txt"), "42\n");
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: testGateway.baseUrl, FX_TEST_GATEWAY_MODELS_URL: testGateway.baseUrl + "/coding-agent/v1/models",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const first = await runFx(["ask", "--json", "--auto", "Read notes.txt and report the value."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(first.code, first.stdout + first.stderr).toBe(0);
      const result = JSON.parse(first.stdout);
      expect(result.output).toBe("Checking the file.\n\nReading its contents.\n\nRead complete.\n\nThe value is 42.");
      expect(direct.bodies).toHaveLength(2);
      const resumed = await runFx(["ask", "--json", "--auto", "--resume", result.session_id, "What was the value?"], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
      expect(JSON.parse(resumed.stdout).output).toBe("Still 42.");
      expect(direct.bodies).toHaveLength(3);
      for (const [index, body] of direct.bodies.slice(1).entries()) {
        const input = JSON.parse(body).input;
        const messages = input.filter((item: { role?: string }) => item.role === "assistant");
        expect(messages.map((item: { phase?: string; content: Array<{ text: string }> }) => ({ phase: item.phase, text: item.content.map((part) => part.text).join("") }))).toEqual([
          { phase: "commentary", text: "Checking the file." },
          { phase: "commentary", text: "Reading its contents." },
          ...(index === 1 ? [{ phase: "commentary", text: "Read complete." }, { phase: "final_answer", text: "The value is 42." }] : []),
        ]);
        expect(input.filter((item: { type?: string }) => item.type === "reasoning")).toEqual([reasoning]);
        const calls = input.filter((item: { type?: string }) => item.type === "function_call");
        const outputs = input.filter((item: { type?: string }) => item.type === "function_call_output");
        expect(calls.map((item: { call_id: string }) => item.call_id)).toEqual(["call_messages"]);
        expect(outputs.map((item: { call_id: string }) => item.call_id)).toEqual(["call_messages"]);
        expect(outputs[0].output).toContain("42");
      }
      expect(testGateway.requests).toHaveLength(0);
    } finally {
      direct.stop(); testGateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("native reasoning snapshots survive tools and saved resume exactly once", async () => {
  for (const provider of ["codex", "grok"] as const) for (const shape of ["both", "terminal-only", "enriched", "conflict", "identity-conflict"] as const) {
    const conflict = shape === "conflict" || shape === "identity-conflict";
    const profile = mkdtempSync(join(tmpdir(), "fx-reasoning-snapshot-"));
    const testGateway = startFakeGateway([]);
    const model = "fixture-model";
    const signature = "REASONING_SNAPSHOT_CONTEXT";
    const reasoning = { id: "rs_snapshot", type: "reasoning", summary: [], encrypted_content: signature };
    const call = { id: "fc_snapshot", type: "function_call", call_id: "call_snapshot", name: "read_file", arguments: JSON.stringify({ path: "notes.txt" }) };
    const events: object[] = [{ type: "response.output_item.added", output_index: 0, item: { id: reasoning.id, type: reasoning.type, summary: [] } }];
    if (shape !== "terminal-only") events.push({ type: "response.output_item.done", output_index: 0, item: shape === "enriched" || shape === "identity-conflict" ? { id: reasoning.id, type: reasoning.type, summary: [] } : reasoning });
    events.push(
      { type: "response.output_item.added", output_index: 1, item: { ...call, arguments: "" } },
      { type: "response.function_call_arguments.done", output_index: 1, item_id: call.id, arguments: call.arguments },
      { type: "response.completed", response: { status: "completed", output: [{ ...reasoning, id: shape === "identity-conflict" ? "rs_replacement" : reasoning.id, encrypted_content: shape === "conflict" ? "CONFLICTING_CONTEXT" : signature }, call] } },
    );
    const answer = () => fakeGatewaySse([
      { type: "response.output_text.delta", delta: "REASONING_SNAPSHOT_OK" },
      { type: "response.completed", response: { status: "completed" } },
    ]);
    const responses = [fakeGatewaySse(events), answer(), answer()];
    const direct = provider === "codex" ? startFakeCodexToolLoop({ responses, model }) : startFakeGrokToolLoop({ responses, model });
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
      else writeSeededGrokLogin(profile, direct.accessToken);
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
      writeFileSync(join(profile, "notes.txt"), "SETTLED_READ_RESULT\n");
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: testGateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: testGateway.baseUrl + "/coding-agent/v1/models",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const first = await runFx(["ask", "--json", "--auto", "Read notes.txt and summarize it."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(first.code, provider + "/" + shape + ": " + first.stdout + first.stderr).toBe(conflict ? 1 : 0);
      expect(first.signal).toBeNull();
      const result = JSON.parse(first.stdout);
      if (conflict) {
        expect(result.error).toBe("ResponsesReasoningConflict");
        expect(result.tool_calls).toEqual([]);
        expect(direct.bodies).toHaveLength(1);
        continue;
      }
      expect(result.output).toBe("REASONING_SNAPSHOT_OK");
      expect(first.stderr).toMatch(/^(?:● Reading\x1b\[0m\n)?Reading notes\.txt\n$/);
      expect(direct.bodies).toHaveLength(2);
      const saved = savedText(profile, result.session_id);
      expect(saved).toContain(signature);
      const resumed = await runFx(["ask", "--json", "--auto", "--resume", result.session_id, "Continue without tools."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
      expect(resumed.stderr).toBe("");
      expect(direct.bodies).toHaveLength(3);
      for (const body of direct.bodies.slice(1)) {
        const input = JSON.parse(body).input as Array<{ type: string; encrypted_content?: string; call_id?: string; output?: string }>;
        expect(input.filter((item) => item.type === "reasoning").map((item) => item.encrypted_content)).toEqual([signature]);
        const results = input.filter((item) => item.type === "function_call_output");
        expect(results).toHaveLength(1);
        expect(results[0].call_id).toBe(call.call_id);
        expect(results[0].output).toContain("SETTLED_READ_RESULT");
      }
      expect(testGateway.requests).toHaveLength(0);
    } finally {
      direct.stop(); testGateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("native final snapshots preserve completed items and reject conflicting kinds", async () => {
  for (const provider of ["codex", "grok"] as const) for (const shape of ["null", "empty", "kind-at-item", "kind-at-terminal"] as const) {
    const conflict = shape.startsWith("kind-");
    const profile = mkdtempSync(join(tmpdir(), "fx-output-consistency-"));
    const gateway = startFakeGateway([]);
    const model = "fixture-model";
    const reasoning = { type: "reasoning", id: "rs_snapshot", summary: [], encrypted_content: "SNAPSHOT_REASONING" };
    const message = (id: string, text: string, phase: string) => ({ type: "message", id, role: "assistant", status: "completed", phase, content: [{ type: "output_text", text, annotations: [] }] });
    const progress = message("msg_progress", "Inspecting.", "commentary");
    const call = { type: "function_call", id: "fc_snapshot", call_id: "call_snapshot", name: "read_file", arguments: JSON.stringify({ path: "notes.txt" }) };
    const replacement = message("msg_replacement", "CONFLICTING_TEXT", "final_answer");
    const events: object[] = [
      { type: "response.output_item.done", output_index: 0, item: reasoning },
      { type: "response.output_item.done", output_index: 1, item: progress },
      { type: "response.output_item.added", output_index: 2, item: { ...call, arguments: "" } },
      { type: "response.function_call_arguments.done", output_index: 2, item_id: call.id, arguments: call.arguments },
      { type: "response.output_item.done", output_index: 2, item: shape === "kind-at-item" ? replacement : call },
      { type: "response.completed", response: { status: "completed", output: shape === "kind-at-terminal" ? [reasoning, progress, replacement] : shape === "empty" ? [] : null } },
    ];
    const answer = (text: string) => fakeGatewaySse([
      { type: "response.output_item.done", output_index: 0, item: message("msg_answer", text, "final_answer") },
      { type: "response.completed", response: { status: "completed", output: null } },
    ]);
    const responses = [fakeGatewaySse(events), answer("SNAPSHOT_OK"), answer("RESUMED_OK")];
    const direct = provider === "codex" ? startFakeCodexToolLoop({ model, responses }) : startFakeGrokToolLoop({ model, responses });
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
      else writeSeededGrokLogin(profile, direct.accessToken);
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
      writeFileSync(join(profile, "notes.txt"), "SNAPSHOT_READ_RESULT\n");
      const tracePath = join(profile, "trace.log");
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,gateway,tool",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_TEST_GATEWAY_MODELS_URL: gateway.baseUrl + "/coding-agent/v1/models",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const first = await runFx(["ask", "--json", "--auto", "Read notes.txt and report the result."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(first.code, provider + "/" + shape + ": " + first.stdout + first.stderr).toBe(conflict ? 1 : 0);
      expect(first.signal).toBeNull();
      const result = JSON.parse(first.stdout);
      expect(direct.bodies).toHaveLength(conflict ? 1 : 2);
      const trace = readFileSync(tracePath, "utf8");
      if (conflict) {
        expect(result.error).toBe("ResponsesOutputItemConflict");
        expect(result.tool_calls).toEqual([]);
        expect(trace).not.toContain("after_tool_execution");
        expect(result.output).not.toContain("CONFLICTING_TEXT");
      } else {
        expect(result.output).toBe("Inspecting.\n\nSNAPSHOT_OK");
        expect(withoutCallDetails(result.tool_calls)).toEqual([{ name: "read_file", status: "success" }]);
        expect(trace).toContain("after_tool_execution");
      }
      const detail = await runFx(["session", "--json", "--id", result.session_id], { cwd: profile, env });
      expect(detail.code).toBe(0);
      const history = JSON.parse(detail.stdout).history;
      expect(history).toHaveLength(1);
      expect(history[0].kind).toBe(conflict ? "interrupted" : "assistant");
      expect(history[0].execution?.tool_steps ?? []).toHaveLength(conflict ? 0 : 1);
      const resumed = await runFx(["ask", "--json", "--auto", "--resume", result.session_id, "Continue without tools."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
      expect(resumed.stderr).toBe("");
      expect(JSON.parse(resumed.stdout).output).toBe(conflict ? "SNAPSHOT_OK" : "RESUMED_OK");
      expect(direct.bodies).toHaveLength(conflict ? 2 : 3);
      for (const body of direct.bodies.slice(1)) {
        const input = JSON.parse(body).input;
        const calls = input.filter((item: { type?: string }) => item.type === "function_call");
        const outputs = input.filter((item: { type?: string }) => item.type === "function_call_output");
        expect(calls.map((item: { call_id: string }) => item.call_id)).toEqual(conflict ? [] : ["call_snapshot"]);
        expect(outputs).toHaveLength(conflict ? 0 : 1);
        if (!conflict) {
          expect(outputs[0].output).toContain("SNAPSHOT_READ_RESULT");
          expect(input.filter((item: { type?: string }) => item.type === "reasoning")).toEqual([reasoning]);
          expect(input.find((item: { phase?: string }) => item.phase === "commentary").content[0].text).toBe("Inspecting.");
        }
      }
      expect(gateway.requests).toHaveLength(0);
    } finally {
      direct.stop(); gateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("native discarded prose keeps tool continuation and saved resume valid", async () => {
  for (const provider of ["codex", "grok"] as const) for (const mismatch of [false, true]) for (const multiple of [false, true]) {
    const profile = mkdtempSync(join(tmpdir(), "fx-discarded-prose-"));
    const gateway = startFakeGateway([]);
    const model = "fixture-model";
    const prose = mismatch ? "我会先检查锁文件和依赖清单。" : "I will read the notes next.";
    const reasoning = { type: "reasoning", id: "rs_filtered", summary: [], encrypted_content: "RETAINED_REASONING" };
    const message = (id: string, text: string, phase?: string) => ({ type: "message", id, role: "assistant", status: "completed", ...(phase ? { phase } : {}), content: [{ type: "output_text", text, annotations: [] }] });
    const messages = multiple ? [message("msg_first", prose), message("msg_second", prose)] : [message("msg_first", prose, "commentary")];
    const call = { type: "function_call", id: "fc_filtered", call_id: "call_filtered", name: "read_file", arguments: JSON.stringify({ path: "notes.txt" }) };
    const toolIndex = messages.length + 1;
    const answer = (text: string) => fakeGatewaySse([
      { type: "response.output_item.done", output_index: 0, item: message("msg_answer", text) },
      { type: "response.completed", response: { status: "completed", output: null } },
    ]);
    const responses = [fakeGatewaySse([
      { type: "response.output_item.done", output_index: 0, item: reasoning },
      ...messages.map((item, index) => ({ type: "response.output_item.done", output_index: index + 1, item })),
      { type: "response.output_item.added", output_index: toolIndex, item: { ...call, arguments: "" } },
      { type: "response.function_call_arguments.done", output_index: toolIndex, item_id: call.id, arguments: call.arguments },
      { type: "response.output_item.done", output_index: toolIndex, item: call },
      { type: "response.completed", response: { status: "completed", output: [reasoning, ...messages, call] } },
    ]), answer("The notes were checked."), answer("The saved session remains usable.")];
    const direct = provider === "codex" ? startFakeCodexToolLoop({ model, responses }) : startFakeGrokToolLoop({ model, responses });
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
      else writeSeededGrokLogin(profile, direct.accessToken);
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
      writeFileSync(join(profile, "notes.txt"), "FILTERED_READ_RESULT\n");
      const tracePath = join(profile, "trace.log");
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,gateway,tool",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_TEST_GATEWAY_MODELS_URL: gateway.baseUrl + "/coding-agent/v1/models",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const first = await runFx(["ask", "--json", "--auto", "Please read the notes.txt file and explain the result."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(first.code, provider + "/" + mismatch + "/" + multiple + ": " + first.stdout + first.stderr).toBe(0);
      expect(first.signal).toBeNull();
      const result = JSON.parse(first.stdout);
      expect(withoutCallDetails(result.tool_calls)).toEqual([{ name: "read_file", status: "success" }]);
      expect(result.output).toBe(mismatch ? "The notes were checked." : messages.map(() => prose).join("\n\n") + "\n\nThe notes were checked.");
      expect(direct.bodies).toHaveLength(2);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace.includes("prose_discarded=true")).toBe(mismatch);
      const detail = await runFx(["session", "--json", "--id", result.session_id], { cwd: profile, env });
      expect(detail.code).toBe(0);
      expect(JSON.parse(detail.stdout).history).toHaveLength(1);
      const resumed = await runFx(["ask", "--json", "--auto", "--resume", result.session_id, "Please confirm the saved result without tools."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
      expect(resumed.stderr).toBe("");
      expect(JSON.parse(resumed.stdout).tool_calls).toEqual([]);
      expect(JSON.parse(resumed.stdout).output).toBe("The saved session remains usable.");
      expect(direct.bodies).toHaveLength(3);
      for (const body of direct.bodies.slice(1)) {
        const input = JSON.parse(body).input;
        expect(input.filter((item: { type?: string }) => item.type === "reasoning")).toEqual([reasoning]);
        expect(input.filter((item: { type?: string }) => item.type === "function_call").map((item: { call_id: string }) => item.call_id)).toEqual([call.call_id]);
        expect(input.filter((item: { type?: string }) => item.type === "function_call_output")).toHaveLength(1);
        expect(body).toContain("FILTERED_READ_RESULT");
        if (mismatch) expect(body).not.toContain(prose);
      }
      expect(gateway.requests).toHaveLength(0);
    } finally {
      direct.stop(); gateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("native terminal outcomes preserve recovery and incomplete warnings", async () => {
  for (const provider of ["gateway", "codex", "grok"] as const) for (const mode of ["transient", "partial", "tool", "rejected", "rejected-partial", "length", "length-with-status"]) {
    const native = provider !== "gateway";
    if (!native && mode !== "transient") continue;
    const profile = mkdtempSync(join(tmpdir(), "fx-native-outcomes-"));
    const model = native ? "fixture-model" : FAKE_GATEWAY_MODEL;
    const limited = mode.startsWith("length");
    const rejected = mode.startsWith("rejected");
    const event = (text: string) => native
      ? { type: "response.output_text.delta", output_index: 0, content_index: 0, delta: text }
      : { type: "text-delta", id: "answer", delta: text };
    const terminal = native
      ? { type: "response.completed", response: { id: "resp_ok", status: "completed", output: [], usage: { input_tokens: 1, output_tokens: 1 } } }
      : { type: "finish", finishReason: { unified: "stop" } };
    const events: object[] = [];
    if (mode === "partial") events.push(event("DISCARDED_PREVIEW"));
    if (mode === "rejected-partial") events.push(event("REJECTED_PARTIAL"));
    if (limited) events.push(event("LIMITED_ANSWER"));
    if (mode === "tool" || rejected) {
      writeFileSync(join(profile, "read-me.txt"), "must not be read by the failed attempt");
      events.push({ type: "response.output_item.added", output_index: 1, item: { type: "function_call", id: "fc_failed", call_id: "failed", name: "read_file", arguments: JSON.stringify({ path: "read-me.txt" }) } });
    }
    const failure = { code: rejected ? "invalid_prompt" : "server_error", message: rejected ? "OUTCOME_REJECTED" : "OUTCOME_RETRY" };
    if (limited) events.push({ type: "response.incomplete", response: { id: "resp_limited", ...(mode === "length-with-status" ? { status: "incomplete" } : {}), output: [], incomplete_details: { reason: "max_output_tokens" } } });
    else if (native) events.push({ type: "response.failed", response: { id: "resp_failed", status: "failed", error: failure, output: [], usage: null } });
    else events.push({ type: "error", error: failure }, { type: "finish", finishReason: { unified: "error" } });
    const replies = [fakeGatewaySse(events), fakeGatewaySse([event("RECOVERED_OK"), terminal])];
    const gateway = startFakeGateway(native ? [] : replies);
    const direct = provider === "codex" ? startFakeCodexToolLoop({ model, responses: replies })
      : provider === "grok" ? startFakeGrokToolLoop({ model, responses: replies }) : null;
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct!.accessToken);
      else if (provider === "grok") writeSeededGrokLogin(profile, direct!.accessToken);
      mkdirSync(join(profile, ".fx"), { recursive: true });
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [native ? provider + "_model" : "model"]: model }));
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: native ? undefined : model,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_TEST_GATEWAY_MODELS_URL: gateway.baseUrl + "/coding-agent/v1/models",
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct?.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct?.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct?.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct?.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: direct && "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const result = await runFx(["ask", "--json", "--auto", "Report the supplied answer without using tools."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(result.signal).toBeNull();
      expect(result.code, result.stdout + result.stderr).toBe(rejected ? 1 : 0);
      // A cut answer goes on in a second request, as a failed one is retried.
      expect(direct ? direct.bodies.length : gateway.requests.length).toBe(rejected ? 1 : 2);
      const output = JSON.parse(result.stdout);
      expect(output.tool_calls).toEqual([]);
      if (rejected) {
        expect(result.stderr).toContain("invalid_prompt: OUTCOME_REJECTED");
        expect(result.stderr).not.toContain("retrying");
        expect(result.stderr).not.toMatch(/· in \d+/);
        if (mode === "rejected-partial") {
          const detail = await runFx(["session", "--json", "--id", output.session_id], { cwd: profile, env });
          expect(detail.code).toBe(0);
          const history = JSON.parse(detail.stdout).history;
          expect(history).toHaveLength(1);
          expect(history[0].kind).toBe("interrupted");
          expect(history[0].assistant).toBe("REJECTED_PARTIAL");
          expect(history[0].execution?.tool_steps ?? []).toEqual([]);
          expect(history[0].tool_call).toBeNull();
          expect(history[0].completed_tool_names).toEqual([]);
          const resumed = await runFx(["ask", "--json", "--auto", "--resume", output.session_id, "Continue from the saved partial answer without using tools."], { cwd: profile, env, timeoutMs: TIMEOUT });
          expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
          expect(JSON.parse(resumed.stdout).output).toBe("RECOVERED_OK");
          expect(direct!.bodies).toHaveLength(2);
          const input = JSON.parse(direct!.bodies[1]).input;
          expect(JSON.stringify(input)).toContain("REJECTED_PARTIAL");
          expect(input.filter((item: { type?: string }) => item.type === "function_call")).toEqual([]);
        }
      } else {
        // The reply that finishes a cut answer joins it, so the answer is whole.
        const answer = limited ? "LIMITED_ANSWERRECOVERED_OK" : "RECOVERED_OK";
        expect(output.final_output).toBe(answer);
        if (limited) {
          expect(result.stderr).toContain("Asking the model to continue from where it stopped.");
          expect(direct!.bodies[1]).toContain("LIMITED_ANSWER");
          expect(direct!.bodies[1]).toContain("Continue exactly where it stopped, without repeating it.");
        }
        // A retry shows the recovery module's wording, never the provider's detail.
        else expect(result.stderr).toMatch(/^\[notice\] Gateway error · in 1s \(try 2\)$/m);
        const detail = await runFx(["session", "--json", "--id", output.session_id], { cwd: profile, env });
        expect(detail.code).toBe(0);
        const history = JSON.parse(detail.stdout).history;
        expect(history).toHaveLength(1);
        expect(history[0].assistant).toBe(answer);
        expect(history[0].execution.tool_steps).toEqual([]);
        if (mode === "partial") expect(direct!.bodies[1]).not.toContain("DISCARDED_PREVIEW");
      }
      if (native) expect(gateway.requests).toHaveLength(0);
    } finally {
      direct?.stop();
      gateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("provider SSE framing preserves saved and resumed answers", async () => {
  const prefix = "CONTROL_PREFIX\n", answer = "EXPECTED_FINAL";
  for (const provider of ["gateway", "codex", "grok"] as const) for (const mode of ["no-space", "multiline", "invalid"]) {
    const profile = mkdtempSync(join(tmpdir(), "fx-sse-framing-"));
    const native = provider !== "gateway";
    const model = native ? "fixture-model" : FAKE_GATEWAY_MODEL;
    const event = (text: string) => native
      ? { type: "response.output_text.delta", output_index: 0, content_index: 0, delta: text }
      : { type: "text-delta", id: "answer", delta: text };
    const terminal = native
      ? { type: "response.completed", response: { status: "completed" } }
      : { type: "finish", finishReason: { unified: mode === "invalid" ? "tool-calls" : "stop" } };
    const frame = (value: object) => "data: " + JSON.stringify(value) + "\n\n";
    let wire = frame(event(prefix));
    if (mode === "invalid") {
      const input = { path: "read-me.txt" };
      writeFileSync(join(profile, "read-me.txt"), "not admitted");
      if (native) {
        const item = { type: "function_call", id: "fc_read", call_id: "read", name: "read_file", arguments: JSON.stringify(input) };
        wire += frame({ type: "response.output_item.added", output_index: 1, item });
        wire += frame({ type: "response.output_item.done", output_index: 1, item });
      } else wire += frame({ type: "tool-call", toolCallId: "read", toolName: "read_file", input });
      wire += "data: {invalid-json}\n\n";
    } else if (mode === "no-space") wire += "data:" + JSON.stringify(event(answer)) + "\n\n";
    else wire += JSON.stringify(event(answer), null, 2).split("\n").map(line => "data: " + line).join("\n") + "\n\n";
    wire += frame(terminal);
    if (mode === "multiline") wire = "\ufeff" + wire.replaceAll("\n", "\r\n");
    const replies = [new Response(wire, { headers: { "content-type": "text/event-stream" } }), native
      ? fakeGatewaySse([event("RESUME_OK"), { type: "response.completed", response: { status: "completed" } }])
      : fakeGatewayFinalText("RESUME_OK")];
    const gateway = startFakeGateway(native ? [] : replies);
    const direct = provider === "codex" ? startFakeCodexToolLoop({ model, responses: replies })
      : provider === "grok" ? startFakeGrokToolLoop({ model, responses: replies }) : null;
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct!.accessToken);
      else if (provider === "grok") writeSeededGrokLogin(profile, direct!.accessToken);
      mkdirSync(join(profile, ".fx"), { recursive: true });
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [native ? provider + "_model" : "model"]: model }));
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: native ? undefined : model,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_TEST_GATEWAY_MODELS_URL: gateway.baseUrl + "/coding-agent/v1/models",
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct?.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct?.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct?.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct?.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: direct && "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const first = await runFx(["ask", "--json", "--auto", "Report the supplied answer."], { cwd: profile, env, timeoutMs: TIMEOUT });
      const output = JSON.parse(first.stdout);
      expect(first.signal).toBeNull();
      // An event that is not JSON is resent like a dropped stream, whichever
      // provider sent it.
      const resent = mode === "invalid";
      expect(direct ? direct.bodies.length : gateway.requests.length).toBe(resent ? 2 : 1);
      if (resent) {
        expect(first.code, first.stdout + first.stderr).toBe(0);
        expect(output.output).toContain("RESUME_OK");
        // The tool the broken stream named never runs.
        expect(output.tool_calls).toEqual([]);
      } else {
        expect(first.code, first.stdout + first.stderr).toBe(0);
        expect(first.stderr).toBe("");
        expect(output.output).toBe(prefix + answer);
        const detail = await runFx(["session", "--json", "--id", output.session_id], { cwd: profile, env });
        expect(detail.code).toBe(0);
        expect(JSON.parse(detail.stdout).history[0].assistant).toBe(prefix + answer);
        const resumed = await runFx(["ask", "--json", "--auto", "--resume", output.session_id, "Recall the prior answer."], { cwd: profile, env, timeoutMs: TIMEOUT });
        expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
        expect(resumed.stderr).toBe("");
        expect(direct ? direct.bodies.length : gateway.requests.length).toBe(2);
        const replay = direct ? direct.bodies[1] : gateway.requests[1].body;
        expect(replay).toContain(JSON.stringify(prefix + answer));
      }
      if (native) expect(gateway.requests).toHaveLength(0);
    } finally {
      direct?.stop(); gateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("direct providers reconcile final text before saving or releasing tools", async () => {
  const prefix = "COMMENTARY_ITEM\n", answer = "FINAL_ANSWER_ITEM";
  const display = prefix + "\n\n" + answer;
  for (const provider of ["codex", "grok"] as const) for (const mode of ["streamed", "final-only", "mixed", "terminal-only", "conflict"]) {
    const profile = mkdtempSync(join(tmpdir(), "fx-response-text-"));
    const model = "fixture-model";
    const gateway = startFakeGateway([]);
    const events: object[] = [], items: object[] = [];
    for (const [index, text] of [prefix, answer].entries()) {
      const id = "msg_" + index;
      const part = { type: "output_text", text, annotations: [] };
      const item = { id, type: "message", role: "assistant", status: "completed", content: [part] };
      items.push(item);
      events.push({ type: "response.output_item.added", output_index: index, item: { ...item, status: "in_progress", content: [] } });
      if (mode === "streamed" || (index === 0 && (mode === "mixed" || mode === "conflict"))) {
        events.push({ type: "response.output_text.delta", output_index: index, content_index: 0, item_id: id, delta: text });
      }
      if (mode === "conflict" && index === 0) {
        events.push({ type: "response.output_item.added", output_index: 2, item: { type: "function_call", id: "fc_write", call_id: "write", name: "write_file", arguments: JSON.stringify({ path: "must-not-exist.txt", content: "not admitted" }) } });
        events.push({ type: "response.output_text.done", output_index: 0, content_index: 0, item_id: id, text: "CONFLICTING_FINAL" });
        break;
      }
      if (mode !== "terminal-only") events.push(
        { type: "response.output_text.done", output_index: index, content_index: 0, item_id: id, text },
        { type: "response.content_part.done", output_index: index, content_index: 0, item_id: id, part },
        { type: "response.output_item.done", output_index: index, item },
      );
    }
    events.push({ type: "response.completed", response: { status: "completed", output: items } });
    const responses = [fakeGatewaySse(events), fakeGatewaySse([
      { type: "response.output_text.delta", delta: "RESUME_OK" },
      { type: "response.completed", response: { status: "completed" } },
    ])];
    const direct = provider === "codex" ? startFakeCodexToolLoop({ model, responses }) : startFakeGrokToolLoop({ model, responses });
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
      else writeSeededGrokLogin(profile, direct.accessToken);
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_TEST_GATEWAY_MODELS_URL: gateway.baseUrl + "/coding-agent/v1/models",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
      };
      const first = await runFx(["ask", "--json", "--auto", "Report both response items."], { cwd: profile, env, timeoutMs: TIMEOUT });
      const output = JSON.parse(first.stdout);
      expect(first.signal).toBeNull();
      expect(direct.bodies).toHaveLength(1);
      expect(existsSync(join(profile, "must-not-exist.txt"))).toBe(false);
      if (mode === "conflict") {
        expect(first.code, first.stdout + first.stderr).toBe(1);
        expect(output.error).toBe("ResponsesTextConflict");
        expect(output.tool_calls).toEqual([]);
      } else {
        expect(first.code, first.stdout + first.stderr).toBe(0);
        expect(first.stderr).toBe("");
        expect(output.output).toBe(display);
        expect(output.final_output).toBe(display);
        const detail = await runFx(["session", "--json", "--id", output.session_id], { cwd: profile, env });
        expect(detail.code).toBe(0);
        expect(JSON.parse(detail.stdout).history[0].assistant).toBe(display);
        const resumed = await runFx(["ask", "--json", "--auto", "--resume", output.session_id, "Recall the prior answer."], { cwd: profile, env, timeoutMs: TIMEOUT });
        expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
        expect(resumed.stderr).toBe("");
        expect(direct.bodies).toHaveLength(2);
        const replay = JSON.parse(direct.bodies[1]).input.filter((entry: { role?: string }) => entry.role === "assistant");
        expect(replay.map((entry: { content: Array<{ text?: string }> }) => entry.content.map(part => part.text).join(""))).toEqual([prefix, answer]);
      }
      expect(gateway.requests).toHaveLength(0);
    } finally {
      direct.stop(); gateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("direct providers keep images with their users through tools and resume", async () => {
  for (const provider of ["codex", "grok"] as const) {
    const profile = mkdtempSync(join(tmpdir(), "fx-native-image-history-"));
    const model = "fixture-model";
    const testGateway = startFakeGateway([]);
    const terminal = { type: "response.completed", response: { status: "completed", usage: { input_tokens: 50_000, output_tokens: 10 } } };
    const responses = [
      fakeGatewaySse([
        { type: "response.output_item.added", output_index: 0, item: { type: "function_call", call_id: "read_1", name: "read_file", arguments: "" } },
        { type: "response.function_call_arguments.done", output_index: 0, arguments: JSON.stringify({ path: "fixture.txt" }) },
        terminal,
      ]),
      ...Array.from({ length: 3 }, () => fakeGatewaySse([
        { type: "response.output_text.delta", delta: "IMAGE_HISTORY_OK" }, terminal,
      ])),
    ];
    const direct = provider === "codex"
      ? startFakeCodexToolLoop({ responses, model, inputModalities: ["text", "image"] })
      : startFakeGrokToolLoop({ responses, model });
    try {
      if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
      else writeSeededGrokLogin(profile, direct.accessToken);
      writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
      writeFileSync(join(profile, "fixture.txt"), "fixture text");
      const firstImage = readFileSync(join(REPO_ROOT, "tests/e2e/fixtures/favicon.png"));
      const secondImage = readFileSync(join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png"));
      const firstPath = join(profile, "first.png"), secondPath = join(profile, "second.png");
      writeFileSync(firstPath, firstImage); writeFileSync(secondPath, secondImage);
      const firstUrl = "data:image/png;base64," + firstImage.toString("base64");
      const secondUrl = "data:image/png;base64," + secondImage.toString("base64");
      const env = {
        HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: testGateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: testGateway.baseUrl + "/coding-agent/v1/models",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl,
        FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl,
        FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
        FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
        FX_TRACE_LOG: join(profile, "trace.log"), FX_TRACE_SCOPES: "context_compaction",
      };
      const firstPrompt = "Read fixture.txt, then describe the attached image.";
      const secondPrompt = "Compare the earlier image with this new image.";
      // Each image's message starts with a note naming its saved copy.
      const imageOwners = (raw: string): Array<{ text: string; images: string[] }> => JSON.parse(raw).input
        .filter((entry: { role?: string }) => entry.role === "user")
        .map((entry: { content: Array<{ type: string; text?: string; image_url?: string }> }) => ({
          text: entry.content.filter(part => part.type === "input_text").map(part => part.text).join("")
            .replace(/^(\[Image #\d+ \(image\/png\) is saved at "[^"\n]*"\.\]\n)+/, ""),
          images: entry.content.filter(part => part.type === "input_image").map(part => part.image_url!),
        }))
        .filter((entry: { images: string[] }) => entry.images.length > 0);
      const firstOwner = { text: firstPrompt, images: [firstUrl] };
      const secondOwner = { text: secondPrompt, images: [secondUrl] };
      const first = await runFx(["ask", "--json", "--auto", "--image", firstPath, firstPrompt], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(first.code, first.stdout + first.stderr).toBe(0);
      expect(first.signal).toBeNull();
      const sessionId = JSON.parse(first.stdout).session_id;
      expect(withoutCallDetails(JSON.parse(first.stdout).tool_calls)).toEqual([{ name: "read_file", status: "success" }]);
      expect(direct.bodies).toHaveLength(2);
      expect(imageOwners(direct.bodies[0])).toEqual([firstOwner]);
      expect(imageOwners(direct.bodies[1])).toEqual([firstOwner]);
      expect(readFileSync(join(profile, "trace.log"), "utf8")).toContain("has_images=true image_baseline=true");
      unlinkSync(firstPath);
      const second = await runFx(["ask", "--json", "--auto", "--resume", sessionId, "--image", secondPath, secondPrompt], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(second.code, second.stdout + second.stderr).toBe(0);
      expect(second.signal).toBeNull();
      expect(second.stderr).toBe("");
      expect(direct.bodies).toHaveLength(3);
      expect(imageOwners(direct.bodies[2])).toEqual([firstOwner, secondOwner]);
      const third = await runFx(["ask", "--json", "--auto", "--resume", sessionId, "Look again at both earlier images."], { cwd: profile, env, timeoutMs: TIMEOUT });
      expect(third.code, third.stdout + third.stderr).toBe(0);
      expect(third.signal).toBeNull();
      expect(third.stderr).toBe("");
      expect(direct.bodies).toHaveLength(4);
      expect(imageOwners(direct.bodies[3])).toEqual([firstOwner, secondOwner]);
      const detail = await runFx(["session", "--json", "--id", sessionId], { cwd: profile, env });
      expect(detail.code).toBe(0);
      const history = JSON.parse(detail.stdout).history;
      expect(history).toHaveLength(3);
      expect(history.map((turn: { user: { images?: unknown[] } }) => turn.user.images?.length ?? 0)).toEqual([1, 1, 0]);
      expect(testGateway.requests).toHaveLength(0);
    } finally {
      direct.stop(); testGateway.stop();
      rmSync(profile, { recursive: true, force: true });
    }
  }
}, 60_000);

test("provider context accounting is independent of image encoding size", async () => {
  const encodings = equivalentPngEncodings();
  for (const provider of ["gateway", "codex", "grok"] as const) {
    const estimates: number[] = [];
    for (const bytes of encodings) {
      const profile = mkdtempSync(join(tmpdir(), "fx-image-context-"));
      const model = provider === "gateway" ? "fixture/image" : "fixture-model";
      const gateway = startFakeGateway([fakeGatewayFinalText("IMAGE_CONTEXT_OK")], {
        models: [{ id: model, type: "language", tags: ["vision", "file-input", "tool-use"], context_window: 1_000_000 }],
      });
      const responses = [fakeGatewaySse([
        { type: "response.output_text.delta", delta: "IMAGE_CONTEXT_OK" },
        { type: "response.completed", response: { status: "completed" } },
      ])];
      const direct = provider === "codex" ? startFakeCodexToolLoop({ responses, model, inputModalities: ["text", "image"] })
        : provider === "grok" ? startFakeGrokToolLoop({ responses, model }) : null;
      try {
        mkdirSync(join(profile, ".fx"), { recursive: true });
        if (provider === "codex") writeSeededChatGptLogin(profile, direct!.accessToken);
        if (provider === "grok") writeSeededGrokLogin(profile, direct!.accessToken);
        writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [provider + "_model"]: model }), { mode: 0o600 });
        const path = join(profile, "image.png"), trace = join(profile, "trace.log");
        writeFileSync(path, bytes);
        const result = await runFx(["ask", "--json", "--auto", "--no-save", "--image", path, "Describe the attached image."], {
          cwd: profile, timeoutMs: TIMEOUT,
          env: {
            HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined,
            FX_MODEL: provider === "gateway" ? model : undefined, FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: gateway.baseUrl + "/coding-agent/v1/models",
            FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct?.responsesUrl, FX_TEST_OPENAI_CODEX_MODELS_URL: direct?.modelsUrl,
            FX_TEST_XAI_GROK_RESPONSES_URL: direct?.responsesUrl, FX_TEST_XAI_GROK_MODELS_URL: direct?.modelsUrl,
            FX_TEST_XAI_GROK_MODALITIES_URL: direct && "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
            FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "context_compaction",
          },
        });
        expect(result.code, provider + ": " + result.stdout + result.stderr).toBe(0);
        expect(result.signal).toBeNull();
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout).output).toBe("IMAGE_CONTEXT_OK");
        const bodies = direct?.bodies ?? gateway.requests;
        expect(bodies).toHaveLength(1);
        const request = JSON.parse(typeof bodies[0] === "string" ? bodies[0] : bodies[0].body);
        const parts = (request.input ?? request.prompt).flatMap((message: { content: unknown }) => Array.isArray(message.content) ? message.content : []);
        const image = parts.find((part: { type?: string }) => part.type === (provider === "gateway" ? "file" : "input_image"));
        expect(image).toBeDefined();
        expect(provider === "gateway" ? image.data.data : image.image_url).toBe((provider === "gateway" ? "" : "data:image/png;base64,") + bytes.toString("base64"));
        const decision = readFileSync(trace, "utf8");
        expect(decision).toContain("decision=no_op");
        expect(decision).toContain("has_images=true image_baseline=false");
        estimates.push(Number(decision.match(/estimated_tokens=(\d+)/)![1]));
        if (direct) expect(gateway.requests).toHaveLength(0);
      } finally {
        direct?.stop(); gateway.stop();
        rmSync(profile, { recursive: true, force: true });
      }
    }
    expect(estimates[0]).toBe(estimates[1]);
  }
}, 60_000);

test("a direct provider tool id past the session limit runs under an fx id", async () => {
  for (const provider of ["codex", "grok"] as const) {
    for (const bytes of [256, 257]) {
      const profile = mkdtempSync(join(tmpdir(), `fx-${provider}-identity-`));
      const testGateway = startFakeGateway([]);
      const options = { toolCallId: "i".repeat(bytes), toolName: "write_file", toolArguments: { path: "result.txt", content: "saved" } };
      const direct = provider === "codex" ? startFakeCodexToolLoop(options) : startFakeGrokToolLoop(options);
      try {
        if (provider === "codex") writeSeededChatGptLogin(profile, direct.accessToken);
        else writeSeededGrokLogin(profile, direct.accessToken);
        const catalog = await (await fetch(direct.modelsUrl)).json();
        const model = provider === "codex" ? catalog.models[0].slug : catalog.data[0].id;
        writeFileSync(join(profile, ".fx", "settings.json"), JSON.stringify({ provider, [`${provider}_model`]: model }), { mode: 0o600 });
        const env = {
          HOME: profile, AI_GATEWAY_API_KEY: "fixture", VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined,
          FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0",
          FX_GATEWAY_BASE_URL: testGateway.baseUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${testGateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl,
          FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
          FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl,
          FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
          FX_TEST_XAI_GROK_MODALITIES_URL: "modalitiesUrl" in direct ? direct.modalitiesUrl : undefined,
        };
        const result = await runFx(["ask", "--json", "--auto", "Create result.txt containing saved."], { cwd: profile, env, timeoutMs: TIMEOUT });
        // An id fx can store stays the call's id; a longer one gets an fx id.
        const kept = bytes === 256 ? options.toolCallId : "fx_call_1";
        expect(result.code, `${provider}/${bytes}: ${result.stdout}\n${result.stderr}`).toBe(0);
        expect(result.signal).toBeNull();
        expect(existsSync(join(profile, "result.txt"))).toBe(true);
        expect(direct.bodies).toHaveLength(2);
        expect(direct.bodies[1]).toContain(`"call_id":"${kept}"`);
        if (bytes === 257) expect(direct.bodies[1]).not.toContain(options.toolCallId);
        expect(testGateway.requests).toHaveLength(0);
        const json = JSON.parse(result.stdout);
        expect(withoutCallDetails(json.tool_calls)).toEqual([{ name: "write_file", status: "success" }]);
        const detail = await runFx(["session", "--json", "--id", json.session_id], { cwd: profile, env });
        expect(detail.code).toBe(0);
        const history = JSON.parse(detail.stdout).history;
        expect(history).toHaveLength(1);
        expect(history[0].execution.tool_steps[0].tool_calls[0].id).toBe(kept);
      } finally {
        direct.stop(); testGateway.stop();
        rmSync(profile, { recursive: true, force: true });
      }
    }
  }
}, 60_000);

test(
  "ChatGPT tool loops round-trip encrypted reasoning without Gateway leakage",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-chatgpt-tool-loop-"));
    gateway = startFakeGateway([]);
    const codex = startFakeCodexToolLoop();
    try {
      writeSeededChatGptLogin(home, codex.accessToken);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
        { mode: 0o600 },
      );
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Read the README, then finish."],
        {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "gateway-tool-loop-sentinel",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_OPENAI_CODEX_RESPONSES_URL: codex.responsesUrl,
            FX_TEST_OPENAI_CODEX_MODELS_URL: codex.modelsUrl,
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("CODEX_TOOL_LOOP_OK");
      expect(codex.bodies).toHaveLength(2);
      expect(codex.bodies[1]).toContain('"encrypted_content":"opaque-tool-loop"');
      expect(codex.bodies[1]).toContain('"type":"function_call_output"');
      for (const request of [...gateway.requests, ...gateway.modelRequests]) {
        expect(request.headers.get("authorization")).not.toBe(`Bearer ${codex.accessToken}`);
      }
    } finally {
      codex.stop();
    }
  },
  60_000,
);

tmuxTest(
  "Codex remains usable beyond Gateway observation capacity in one process",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-codex-capacity-loop-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    const codex = startFakeCodexCapacityLoop();
    try {
      writeSeededChatGptLogin(home, codex.accessToken);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
        { mode: 0o600 },
      );
      session = await startFx(home, stderrPath, gateway, undefined, undefined, {
        FX_MODEL: undefined,
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: codex.responsesUrl,
        FX_TEST_OPENAI_CODEX_MODELS_URL: codex.modelsUrl,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Read enough lines to complete the capacity loop.");
      await session.waitForReplyAndTurnEnd("CODEX_CAPACITY_65_OK", 120_000);
      expect(codex.bodies).toHaveLength(65);

      await session.sendText("Confirm the same process remains usable.");
      await session.waitForText("CODEX_CAPACITY_NEXT_OK", TIMEOUT);
      expect(codex.bodies).toHaveLength(66);
      expect(await session.captureFullScrollback()).not.toContain("UsageCapacityExceeded");
      expect(gateway.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      codex.stop();
    }
  },
  150_000,
);

test(
  "Grok tool loops round-trip encrypted reasoning without Gateway leakage",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-tool-loop-"));
    gateway = startFakeGateway([]);
    const grok = startFakeGrokToolLoop();
    try {
      writeSeededGrokLogin(home, grok.accessToken, "acct_tool_loop");
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
        { mode: 0o600 },
      );
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Read the README, then finish."],
        {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "gateway-grok-tool-loop-sentinel",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_XAI_GROK_RESPONSES_URL: grok.responsesUrl,
            FX_TEST_XAI_GROK_MODELS_URL: grok.modelsUrl,
            FX_TEST_XAI_GROK_MODALITIES_URL: grok.modalitiesUrl,
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("GROK_TOOL_LOOP_OK");
      expect(grok.bodies).toHaveLength(2);
      expect(grok.bodies[1]).toContain('"encrypted_content":"opaque-grok-tool-loop"');
      expect(grok.bodies[1]).toContain('"type":"function_call_output"');
      for (const request of [...gateway.requests, ...gateway.modelRequests]) {
        expect(request.headers.get("authorization")).not.toContain("grok-tool-loop-token");
      }
    } finally {
      grok.stop();
    }
  },
  60_000,
);

test(
  "Codex CLI login preserves durable auth but does not claim success when activation fails",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-codex-cli-activation-failure-"));
    gateway = startFakeGateway([]);
    chatgptOauth = startFakeChatGptOAuth();
    chatgptOauth.setModels([]);
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...chatgptOauth.env,
    };

    const login = await runCodexLoginWithBrowser(env);
    expect(login.code).toBe(1);
    expect(login.stdout).not.toContain("Signed in with Codex.");
    expect(login.stderr).toContain("fx login: Codex subscription sent a model list fx could not read (HTTP 200). Try again in a moment.");
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(true);
    const settingsPath = join(home, ".fx", "settings.json");
    expect(existsSync(settingsPath)).toBe(false);
  },
  60_000,
);

test(
  "Grok CLI login preserves durable auth but does not claim success when activation fails",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-cli-activation-failure-"));
    gateway = startFakeGateway([]);
    const grok = startFakeGrokOAuth();
    grok.setModels([]);
    try {
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: ENV_TOKEN,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        ...grok.env,
      };

      const login = await runGrokLoginWithBrowser(env);
      expect(login.code).toBe(1);
      expect(login.stdout).not.toContain("Signed in with Grok.");
      expect(login.stderr).toContain("fx login: target model catalog is empty");
      expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
      expect(existsSync(join(home, ".fx", "settings.json"))).toBe(false);
    } finally {
      grok.stop();
    }
  },
  60_000,
);

test(
  "Codex rejects the vision fallback without another provider request",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-codex-vision-disabled-"));
    gateway = startFakeGateway([]);
    const codex = startFakeCodexToolLoop({
      toolName: "vision",
      toolArguments: { image_ids: [1], focus: "Inspect the image." },
      finalText: "CODEX_VISION_DISABLED_OK",
      inputModalities: ["text", "image"],
    });
    try {
      writeSeededChatGptLogin(home, codex.accessToken);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
        { mode: 0o600 },
      );
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Answer without using a vision fallback."],
        {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "gateway-vision-sentinel",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_OPENAI_CODEX_RESPONSES_URL: codex.responsesUrl,
            FX_TEST_OPENAI_CODEX_MODELS_URL: codex.modelsUrl,
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("CODEX_VISION_DISABLED_OK");
      expect(codex.bodies).toHaveLength(2);
      expect(codex.bodies[0]).not.toContain('"name":"vision"');
      const continuation = JSON.parse(codex.bodies[1]) as {
        input: Array<{ type?: string; output?: string }>;
      };
      const toolResult = continuation.input.find(
        (item) => item.type === "function_call_output",
      );
      expect(toolResult?.output).toContain("Vision is unavailable for this request.");
      expect(toolResult?.output).toContain("native image input");
      for (const request of [...gateway.requests, ...gateway.modelRequests]) {
        expect(request.headers.get("authorization")).not.toBe(`Bearer ${codex.accessToken}`);
      }
    } finally {
      codex.stop();
    }
  },
  60_000,
);

test(
  "Grok rejects the vision fallback because native image input owns OCR",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-vision-disabled-"));
    gateway = startFakeGateway([]);
    const grok = startFakeGrokToolLoop({
      toolName: "vision",
      toolArguments: { image_ids: [1], focus: "Inspect the image." },
      finalText: "GROK_VISION_DISABLED_OK",
    });
    try {
      writeSeededGrokLogin(home, grok.accessToken, "acct_vision");
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
        { mode: 0o600 },
      );
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Answer without a vision fallback."],
        {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "gateway-grok-vision-sentinel",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_XAI_GROK_RESPONSES_URL: grok.responsesUrl,
            FX_TEST_XAI_GROK_MODELS_URL: grok.modelsUrl,
            FX_TEST_XAI_GROK_MODALITIES_URL: grok.modalitiesUrl,
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("GROK_VISION_DISABLED_OK");
      expect(grok.bodies).toHaveLength(2);
      expect(grok.bodies[0]).not.toContain('"name":"vision"');
      const continuation = JSON.parse(grok.bodies[1]) as {
        input: Array<{ type?: string; output?: string }>;
      };
      const toolResult = continuation.input.find((item) => item.type === "function_call_output");
      expect(toolResult?.output).toContain("Vision is unavailable for this request.");
      expect(gateway.requests).toHaveLength(0);
    } finally {
      grok.stop();
    }
  },
  60_000,
);

test(
  "Codex automatic review uses gpt-5.6-luna while Gateway review stays untouched",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-codex-auto-review-"));
    writeFileSync(join(home, "provider-review-existing.txt"), "before\n");
    gateway = startFakeGateway([]);
    const codex = startFakeCodexAutoReview();
    try {
      writeSeededChatGptLogin(home, codex.accessToken);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "codex", codex_model: "gpt-5.6-sol" }) + "\n",
        { mode: 0o600 },
      );
      const result = await runFx(
        [
          "ask",
          "--json",
          "--auto",
          "Update provider-review-existing.txt, then finish.",
        ],
        {
          cwd: home,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "gateway-auto-review-sentinel",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_OPENAI_CODEX_RESPONSES_URL: codex.responsesUrl,
            FX_TEST_OPENAI_CODEX_MODELS_URL: codex.modelsUrl,
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("CODEX_AUTO_REVIEW_OK");
      expect(readFileSync(join(home, "provider-review-existing.txt"), "utf8")).toBe("reviewed");
      expect(codex.bodies.map((body) => (JSON.parse(body) as { model: string }).model))
        .toEqual(["gpt-5.6-sol", "gpt-5.6-luna", "gpt-5.6-sol"]);
      expect(codex.bodies[1]).toContain('"name":"permission_decision"');
      expect(codex.bodies[2]).toContain('"type":"function_call_output"');
      expect(codex.bodies[2]).toContain('\\"exit_code\\":0');
      for (const request of gateway.requests) {
        expect(request.body).not.toContain("permission_decision");
      }
    } finally {
      codex.stop();
    }
  },
  60_000,
);

test(
  "provider-local automatic compaction never reaches Gateway",
  async () => {
    for (const provider of ["codex", "grok"] as const) {
      const testHome = mkdtempSync(join(tmpdir(), `fx-${provider}-compaction-`));
      const testGateway = startFakeGateway([]);
      const direct = startFakeProviderCompaction(provider);
      try {
        if (provider === "codex") {
          writeSeededChatGptLogin(testHome, direct.accessToken);
        } else {
          writeSeededGrokLogin(testHome, direct.accessToken);
        }
        writeFileSync(
          join(testHome, ".fx", "settings.json"),
          JSON.stringify(provider === "codex"
            ? { provider, codex_model: direct.workingModel }
            : { provider, grok_model: direct.workingModel }) + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(testHome, "provider-facts.txt"), "Provider facts.\n");
        const options = {
            cwd: testHome,
            env: {
              HOME: testHome,
              AI_GATEWAY_API_KEY: "gateway-compaction-sentinel",
              VERCEL_OIDC_TOKEN: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_AUTO_UPGRADE: "0",
              FX_GATEWAY_BASE_URL: testGateway.baseUrl,
              FX_TRACE_LOG: join(testHome, "compaction.log"),
              FX_TRACE_SCOPES: "agent,core,gateway,stream,context_compaction,session",
              FX_TEST_GATEWAY_MODELS_URL: `${testGateway.baseUrl}/coding-agent/v1/models`,
              FX_TEST_OPENAI_CODEX_RESPONSES_URL: direct.responsesUrl,
              FX_TEST_OPENAI_CODEX_MODELS_URL: direct.modelsUrl,
              FX_TEST_XAI_GROK_RESPONSES_URL: direct.responsesUrl,
              FX_TEST_XAI_GROK_MODELS_URL: direct.modelsUrl,
              FX_TEST_XAI_GROK_MODALITIES_URL: direct.modalitiesUrl,
            },
            timeoutMs: 60_000,
          };
        const catalog = await runFx(["models", "--json"], options);
        expect(catalog.code, `${catalog.stdout}\n${catalog.stderr}\n${JSON.stringify(direct.urls)}`).toBe(0);
        const seeded = await runFx(["ask", "--json", "--yolo", "Keep these provider facts."], options);
        expect(seeded.code).toBe(0);
        const result = await runFx(["ask", "--json", "--yolo", "--resume", JSON.parse(seeded.stdout).session_id, "Continue from those facts."], options);

        expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}\nrequests=${direct.bodies.length}\n${readFileSync(join(testHome, "compaction.log"), "utf8").split("\n").filter((line) => line.includes("context_compaction")).join("\n")}`).toBe(0);
        expect(JSON.parse(result.stdout).output).toContain(`${provider.toUpperCase()}_COMPACTION_CONTINUED`);
        expect(
          direct.bodies.map((body) => (JSON.parse(body) as { model: string }).model),
          JSON.stringify({
            body_lengths: direct.bodies.map((body) => body.length),
          }),
        )
          .toEqual(Array(5).fill(direct.workingModel));
        // The fourth request is the compaction's own, sent without tools.
        expect(direct.bodies.map((body) => ((JSON.parse(body) as { tools?: unknown[] }).tools?.length ?? 0) === 0))
          .toEqual([false, false, false, true, false]);
        expect(direct.authorizations).toEqual(Array(5).fill(`Bearer ${direct.accessToken}`));
        if (provider === "grok") {
          expect(direct.modelOverrides).toEqual(Array(5).fill(direct.workingModel));
        }
        expect(testGateway.requests).toHaveLength(0);
      } finally {
        direct.stop();
        testGateway.stop();
        rmSync(testHome, { recursive: true, force: true });
      }
    }
  },
  120_000,
);

test(
  "Grok automatic review uses grok-4.5 and never reaches Gateway",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-grok-auto-review-"));
    writeFileSync(join(home, "provider-review-existing.txt"), "before\n");
    gateway = startFakeGateway([]);
    const grok = startFakeGrokAutoReview();
    try {
      writeSeededGrokLogin(home, grok.accessToken, "acct_auto_review");
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ provider: "grok", grok_model: "grok-4.20" }) + "\n",
        { mode: 0o600 },
      );
      const result = await runFx(
        [
          "ask",
          "--json",
          "--auto",
          "Update provider-review-existing.txt, then finish.",
        ],
        {
          cwd: home,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "gateway-grok-auto-review-sentinel",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_XAI_GROK_RESPONSES_URL: grok.responsesUrl,
            FX_TEST_XAI_GROK_MODELS_URL: grok.modelsUrl,
            FX_TEST_XAI_GROK_MODALITIES_URL: grok.modalitiesUrl,
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("GROK_AUTO_REVIEW_OK");
      expect(readFileSync(join(home, "provider-review-existing.txt"), "utf8")).toBe("reviewed");
      expect(grok.bodies.map((body) => (JSON.parse(body) as { model: string }).model))
        .toEqual(["grok-4.20", "grok-4.5", "grok-4.20"]);
      expect(grok.bodies[1]).toContain('"name":"permission_decision"');
      expect(grok.bodies[2]).toContain('"type":"function_call_output"');
      expect(grok.bodies[2]).toContain('\\"exit_code\\":0');
      expect(grok.headers).toHaveLength(3);
      for (const [index, headers] of grok.headers.entries()) {
        expect(headers.tokenAuth).toBe("xai-grok-cli");
        expect(headers.authenticateResponse).toBe("authenticate-response");
        expect(headers.clientIdentifier).toBe("fx");
        expect(headers.clientVersion).toBe(pinnedClientVersions.grok);
        expect(headers.modelOverride).toBe(index === 1 ? "grok-4.5" : "grok-4.20");
        expect(headers.grokUserId).toBe("acct_auto_review");
      }
      for (const request of gateway.requests) {
        expect(request.body).not.toContain("permission_decision");
      }
    } finally {
      grok.stop();
    }
  },
  60_000,
);

test(
  "fx login names a connection the sign-in server refused and keeps the saved login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-refused-"));
    writeSeededFxLogin(home);
    const authPath = join(home, ".fx", "auth.json");
    const seededAuthFile = readFileSync(authPath, "utf8");
    // A port nothing listens on: a server that ended gave it back.
    const closed = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") });
    const closedPort = closed.port;
    closed.stop(true);

    const result = await runFx(["login"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_OAUTH_CLIENT_ID: "test-client",
        FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${closedPort}`,
      },
      timeoutMs: TIMEOUT,
    });

    expect(result.code).toBe(1);
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("fx login: failed to sign in: connection refused\n");
    expect(readFileSync(authPath, "utf8")).toBe(seededAuthFile);
  },
  60_000,
);

test(
  "fx login bounds invalid OAuth client fallback to two device requests",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-client-fallback-failure-"));
    writeKeyedSeededFxLogin(home);
    const seededStore = fxLoginStoreSnapshot(home);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { deviceError: "invalid_client", rejectAllDeviceClients: true },
    );

    const result = await runFx(["login"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_OAUTH_CLIENT_ID: "test-client",
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      },
      timeoutMs: TIMEOUT,
    });

    expect(result.code).toBe(1);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/device",
      "POST /oauth/device",
    ]);
    const deviceRequests = oauth.requests.filter(
      (request) => request.path === "/oauth/device",
    );
    expect(deviceRequests).toHaveLength(2);
    expect(deviceRequests[0].clientId).toBe("test-client");
    expect(deviceRequests[1].clientId).toBeDefined();
    expect(deviceRequests[1].clientId).not.toBe("test-client");
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("fx login: failed to sign in\n");
    expect(result.stderr).not.toContain(oauth.providerDetail);
    expect(fxLoginStoreSnapshot(home)).toEqual(seededStore);
  },
  60_000,
);

test(
  "fx login does not fall back for another OAuth device error",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-login-client-no-fallback-"));
    writeKeyedSeededFxLogin(home);
    const seededStore = fxLoginStoreSnapshot(home);
    oauth = startFakeOAuth(
      ACQUIRED_LOGIN_TOKEN,
      undefined,
      3600,
      Number.POSITIVE_INFINITY,
      { deviceError: "invalid_request" },
    );

    const result = await runFx(["login"], {
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_OAUTH_CLIENT_ID: "test-client",
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      },
      timeoutMs: TIMEOUT,
    });

    expect(result.code).toBe(1);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/device",
    ]);
    const deviceRequests = oauth.requests.filter(
      (request) => request.path === "/oauth/device",
    );
    expect(deviceRequests).toHaveLength(1);
    expect(deviceRequests[0].clientId).toBe("test-client");
    expect(result.stdout).toBe("");
    expect(result.stderr).toBe("fx login: failed to sign in\n");
    expect(result.stderr).not.toContain(oauth.providerDetail);
    expect(fxLoginStoreSnapshot(home)).toEqual(seededStore);
  },
  60_000,
);

tmuxTest(
  "missing auth after deferred onboarding preserves the complete prompt",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-preflight-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const imagePath = join(home, "attachment.png");
    writeFileSync(imagePath, Buffer.from("89504e470d0a1a0a72657374", "hex"));
    gateway = startFakeGateway([], {
      models: [{
        id: FAKE_GATEWAY_MODEL,
        tags: ["vision", "file-input", "tool-use"],
      }],
    });

    session = await startFxWithoutAuth(home, stderrPath, gateway);
    const initial = await session.waitForComposer(TIMEOUT);
    expect(initial).not.toContain("Sign in with Vercel");
    expect(initial).not.toContain("Switch credential");

    await session.sendText(`/image ${imagePath}`);
    await session.waitForText("attached image: attachment.png", TIMEOUT);
    await session.sendText(" preserve this exact prompt");
    const blocked = await session.waitForPane(
      (pane) =>
        pane.includes("fx needs access to Vercel AI Gateway") &&
        pane.includes("preserve this exact prompt") &&
        pane.includes("Image 1"),
      TIMEOUT,
    );
    expect(blocked).not.toContain("Welcome to fx");
    expect(blocked).not.toContain("Switch credential");
    expect(gateway.requests).toHaveLength(0);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "cancelling the sign-in a waiting prompt needs drops the prompts held behind it, with one notice",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-cancel-held-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);

    session = await startFxWithoutAuth(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("first unauth prompt");
    await session.waitForPane(
      (pane) => pane.includes("fx needs access to Vercel AI Gateway") && pane.includes("first unauth prompt"),
      TIMEOUT,
    );
    await session.sendText("second unauth prompt");
    await session.waitForText("┋ second unauth prompt", TIMEOUT);
    await session.sendText("third unauth prompt");
    await session.waitForText("┋ third unauth prompt", TIMEOUT);

    await session.sendText("/provider vercel api-key");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForText("Your last 3 prompts had not started, so they were not sent.", TIMEOUT);

    // No held prompt took the first one's place, so none asked for the sign-in again.
    const output = await session.captureFullScrollback();
    expect(output.split("fx needs access to Vercel AI Gateway").length - 1).toBe(1);
    expect(output).not.toContain("┃ second unauth prompt");
    expect(await session.capturePane()).not.toContain("┋ third unauth prompt");
    expect(gateway.requests).toHaveLength(0);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "logout rejects an invalid revocation endpoint and removes the active login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-active-login-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    const tapePath = join(home, "logout.fxtape");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      fakeGatewayFinalText(LOGIN_RESPONSE),
      fakeGatewayFinalText(ENV_RESPONSE),
    ]);
    catcher = startRequestCatcher();
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, catcher.endpoint);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      FX_RECORD: tapePath,
      FX_RECORD_INPUT: "1",
    });
    await session.waitForComposer(TIMEOUT);
    await selectFxLoginCredential(session);
    await session.sendText("prove fx login is active before logout");
    await session.waitForReplyAndTurnEnd(LOGIN_RESPONSE, TIMEOUT);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);

    await session.sendText("/logout");
    const loggedOut = await session.waitForPane(
      (pane) =>
        pane.includes("Signed out of fx.") &&
        pane.includes("remote session could not be revoked"),
      TIMEOUT,
    );
    expect(loggedOut).not.toContain(oauth.providerDetail);
    expect(
      loggedOut.match(/remote session could not be revoked/g) ?? [],
    ).toHaveLength(1);
    expect(anyFxLoginStored(home)).toBe(false);

    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");

    await session.sendText("prove environment auth remains active");
    await session.waitForText(ENV_RESPONSE, TIMEOUT);
    expect(gateway.requests[1].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    // The invalid revocation endpoint must never be called, and logout must
    // not attempt a token refresh on its way out.
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toEqual([]);
    expect(oauth.requests.filter((request) => request.path === "/oauth/revoke")).toEqual([]);
    expect(catcher.requests).toEqual([]);

    const pane = await session.capturePane();
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    session = null;
    expect(existsSync(tracePath)).toBe(true);
    expect(existsSync(tapePath)).toBe(true);
    const trace = readFileSync(tracePath, "utf8");
    for (const secret of [
      LOGIN_TOKEN,
      ENV_TOKEN,
      "seeded-refresh-token",
      oauth.providerDetail,
    ]) {
      expect(pane).not.toContain(secret);
      expect(readFileSync(stderrPath, "utf8")).not.toContain(secret);
      expect(trace).not.toContain(secret);
      expect(tapeHoldsText(tapePath, secret)).toBe(false);
    }
  },
  60_000,
);

function completedRevocations(fakeOAuth: ReturnType<typeof startFakeOAuth>) {
  return fakeOAuth.requests
    .filter((request) => request.path === "/oauth/revoke" && request.revocation)
    .map((request) => request.revocation);
}

async function waitForRevocations(
  fakeOAuth: ReturnType<typeof startFakeOAuth>,
  count: number,
): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (completedRevocations(fakeOAuth).length < count) {
    if (Date.now() > deadline) {
      throw new Error(`Timed out waiting for ${count} token revocations; saw ${completedRevocations(fakeOAuth).length}`);
    }
    await Bun.sleep(25);
  }
}

tmuxTest(
  "quitting right after /logout does not wait on a stalled issuer",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-quit-stalled-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // Longer than the OAuth request deadline, so only cancellation ends it.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { revokeDelayMs: 20_000 });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", 1_000);

    const quitAt = Date.now();
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(10_000)).toBe(true);
    session = null;
    // Shutdown gives the revocation 2 seconds, then cancels it.
    expect(Date.now() - quitAt).toBeLessThan(5_000);
    expect(anyFxLoginStored(home)).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "logout signs out at once while the issuer revokes the session slowly",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-slow-revoke-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // Revoking inline would hold the terminal for both of these delays.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { revokeDelayMs: 3_000 });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", 1_000);
    expect(anyFxLoginStored(home)).toBe(false);
    const draft = "TYPING_WHILE_LOGOUT_REVOKES";
    await session.sendLiteral(draft);
    await session.waitForPane((pane) => pane.includes(draft), 1_000);
    await session.sendKeys("C-u");
    await session.sendKeys("C-k");

    await waitForRevocations(oauth, 2);
    expect(completedRevocations(oauth)).toEqual([
      { tokenTypeHint: "refresh_token", validForm: true },
      { tokenTypeHint: "access_token", validForm: true },
    ]);
    expect(await session.captureFullScrollback()).not.toContain("remote session could not be revoked");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "logout keeps fx running when the issuer's revocation answer is still arriving at its limit",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-revoke-drip-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { revokeDrip: true });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    await waitForRevocations(oauth, 1);
    // Each revocation runs to its 15 s limit before fx reports it.
    await session.waitForText("remote session could not be revoked", 60_000);
    expect(readFileSync(stderrPath, "utf8")).not.toContain("panic");
    const draft = "STILL_RUNNING_AFTER_LOGOUT";
    await session.sendLiteral(draft);
    await session.waitForPane((pane) => pane.includes(draft), TIMEOUT);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  120_000,
);

tmuxTest(
  "logout preserves an active API key when fx login is inactive",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-inactive-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(ENV_RESPONSE)]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    expect(anyFxLoginStored(home)).toBe(false);

    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    await session.sendText("prove the active API key was unchanged");
    await session.waitForText(ENV_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "logout removes an fx login rejected for unsafe permissions",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-rejected-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);
    const authPath = join(home, ".fx", "auth.json");
    chmodSync(authPath, 0o644);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    const loggedOut = await session.waitForText("Signed out of fx.", TIMEOUT);
    expect(existsSync(authPath)).toBe(false);
    expect(anyFxLoginStored(home)).toBe(false);

    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "AI_GATEWAY_API_KEY");
    expect(oauth.requests).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    for (const secret of [
      LOGIN_TOKEN,
      "seeded-refresh-token",
      oauth.providerDetail,
    ]) {
      expect(loggedOut).not.toContain(secret);
    }
  },
  60_000,
);

tmuxTest(
  "logout recalculates auth when local cleanup cannot be completed",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-delete-failure-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(LOGIN_RESPONSE)]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);
    const fxDir = join(home, ".fx");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    // fx reads the seeded login, the old record, in place: a folder in
    // place of its tokens' file makes the sign-out's removal fail.
    const authPath = fxLoginTokensPath(home)!;
    expect(authPath).toBe(join(fxDir, "auth.json"));
    rmSync(authPath);
    mkdirSync(authPath, { mode: 0o700 });

    await session.sendText("/logout");
    const failed = await session.waitForText(
      "Could not confirm durable fx logout. The active source was recalculated.",
      TIMEOUT,
    );
    expect(failed).not.toContain("Signed out of fx.");
    expect(failed).toContain(
      "Warning: signed out locally, but the remote session could not be revoked.",
    );
    expect(existsSync(authPath)).toBe(true);

    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "missing");
    expect(gateway.requests).toHaveLength(0);
    expect(oauth.requests).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "logout with the only credential keeps the shell open and reopens onboarding on the next prompt",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-logout-only-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_SKIP_ONBOARDING: "1",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    await readStatusPanel(session, TIMEOUT, (panel) => panelAuth(panel) === "missing");

    await session.sendText("/provider");
    const picker = await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    expect(picker).not.toContain("Connections");
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("codex"), TIMEOUT);
    await session.sendKeys("C-u");

    const prompt = "prompt waits for auth after logout";
    await session.sendText(prompt);
    const onboarding = await session.waitForPane(
      (pane) =>
        pane.includes(prompt) &&
        pane.includes("Welcome to fx") &&
        pane.includes("Sign in with Vercel") &&
        pane.includes("Add an API key") &&
        pane.includes("esc to set up later"),
      TIMEOUT,
    );
    expect(onboarding).not.toMatch(/^\s+fx login\s+/m);
    expect(onboarding).not.toContain("Switch credential");
    expect(onboarding).not.toContain("Skip for now");
    expect(gateway.requests).toHaveLength(0);
    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "HTTP auth failure names the selected source and suppresses provider detail",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-http-failure-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const providerDetail = `rejected ${ENV_TOKEN} in provider response`;
    gateway = startFakeGateway([
      new Response(JSON.stringify({ error: { message: providerDetail } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
    ]);

    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("exercise interactive auth failure");
    const failed = await session.waitForPane(
      (pane) =>
        pane.includes("AI_GATEWAY_API_KEY authentication failed · HTTP 401") &&
        pane.includes("Run /provider to repair this source."),
      TIMEOUT,
    );

    expect(failed).not.toContain(ENV_TOKEN);
    expect(failed).not.toContain(providerDetail);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  TIMEOUT,
);

tmuxTest(
  "manual compaction refreshes the selected login without losing the draft",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-compact-auth-refresh-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    // The first turn reads a file, so compaction has work to summarize and
    // asks the model with the refreshed login.
    writeFileSync(join(home, "compact-auth-notes.txt"), "notes\n");
    gateway = startFakeGateway([
      fakeGatewayToolCall("compact-auth-read", "read_file", { path: "compact-auth-notes.txt" }),
      fakeGatewayFinalText("COMPACT_AUTH_FIRST_REPLY"),
      fakeGatewayFinalText("COMPACT_AUTH_SECOND_REPLY"),
      fakeGatewayFinalText("The conversation established COMPACT_AUTH_FIRST and COMPACT_AUTH_SECOND."),
      fakeGatewayFinalText("COMPACT_AUTH_CONTINUED"),
    ]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, { tokenDelayMs: 2_000 });
    const expiresAt = Date.now() + 80_000;
    writeSeededFxLogin(home, expiresAt, oauth.issuerUrl, "team_123");
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "auth,input,worker,context_compaction,session",
    }, home);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Remember COMPACT_AUTH_FIRST.");
    await session.waitForReplyAndTurnEnd("COMPACT_AUTH_FIRST_REPLY", TIMEOUT);
    await session.sendText("Remember COMPACT_AUTH_SECOND.");
    await session.waitForReplyAndTurnEnd("COMPACT_AUTH_SECOND_REPLY", TIMEOUT);
    expect(gateway.requests).toHaveLength(3);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(0);
    await Bun.sleep(Math.max(0, expiresAt - 60_000 + 100 - Date.now()));
    await readStatusPanel(session, TIMEOUT, (panel) => panel.fields.Auth?.split(" · ").includes("expired") === true);
    const sessionIds = rootSessionIds(home);
    expect(sessionIds).toHaveLength(1);
    const historyPath = join(sessionDir(home, sessionIds[0]!), "log.jsonl");
    const before = readFileSync(historyPath, "utf8");
    await session.sendText("/compact");
    await waitForTrace(tracePath, "manual_compaction_auth_pending", TIMEOUT);
    expect(gateway.requests).toHaveLength(3);
    await session.sendText("/compact");
    await session.sendLiteral("PRESERVE_COMPACTION_DRAFT");
    await session.waitForText("PRESERVE_COMPACTION_DRAFT", 1_000);
    // Wait for durable publication, the activity row to clear, and the
    // success line, which arrives as a queued notice just after the row clears.
    await session.waitForPane((pane) =>
      pane.includes("PRESERVE_COMPACTION_DRAFT") &&
      !/Compacting|Stopping compaction/.test(pane) &&
      /Context compacted \((?:\d+h)?(?:\d+m)?\d+s\)/.test(pane) &&
      readFileSync(historyPath, "utf8").includes('"kind":"compacted"'),
    TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("PRESERVE_COMPACTION_DRAFT");
    expect(scrollback).toMatch(/Context compacted \((?:\d+h)?(?:\d+m)?\d+s\)/);
    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);
    expect(gateway.requests).toHaveLength(4);
    expect(gateway.requests[3].headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(JSON.parse(gateway.requests[3].body).tools ?? []).toHaveLength(0);
    expect(readFileSync(historyPath, "utf8").startsWith(before)).toBe(true);
    const records = parseCompleteJsonlLines(readFileSync(historyPath, "utf8"));
    expect(records.filter((record) => record.kind === "compacted")).toHaveLength(1);
    await session.sendKeys("C-u");
    await session.sendText("Continue after the manual compaction.");
    await session.waitForReplyAndTurnEnd("COMPACT_AUTH_CONTINUED", TIMEOUT);
    expect(gateway.requests).toHaveLength(5);
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const trace = readFileSync(tracePath, "utf8");
    for (const secret of [LOGIN_TOKEN, ACQUIRED_LOGIN_TOKEN, "seeded-refresh-token", "acquired-refresh-token"]) expect(trace).not.toContain(secret);
  },
  90_000,
);

for (const outcome of ["failure", "cancel"] as const) {
  tmuxTest(`manual compaction auth ${outcome} preserves the session and accepts a later prompt`, async () => {
    home = mkdtempSync(join(tmpdir(), `fx-compact-auth-${outcome}-`));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([
      fakeGatewayFinalText("AUTH_BOUNDARY_FIRST_REPLY"),
      fakeGatewayFinalText("AUTH_BOUNDARY_SECOND_REPLY"),
      fakeGatewayFinalText("AUTH_BOUNDARY_RECOVERED"),
    ]);
    oauth = startFakeOAuth(outcome === "failure" ? null : ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      tokenDelayMs: outcome === "cancel" ? 10_000 : 1_000,
    });
    const expiresAt = Date.now() + 80_000;
    writeSeededFxLogin(home, expiresAt, oauth.issuerUrl, "team_123");
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ credential_source: "fx_login" }));
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      FX_TRACE_SCOPES: "auth,input,worker,context_compaction,session",
    }, home);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Remember AUTH_BOUNDARY_FIRST.");
    await session.waitForReplyAndTurnEnd("AUTH_BOUNDARY_FIRST_REPLY", TIMEOUT);
    await session.sendText("Remember AUTH_BOUNDARY_SECOND.");
    await session.waitForReplyAndTurnEnd("AUTH_BOUNDARY_SECOND_REPLY", TIMEOUT);
    const sessionIds = rootSessionIds(home);
    expect(sessionIds).toHaveLength(1);
    const historyPath = join(sessionDir(home, sessionIds[0]!), "log.jsonl");
    const before = readFileSync(historyPath, "utf8");
    expect(gateway.requests).toHaveLength(2);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(0);
    await Bun.sleep(Math.max(0, expiresAt - 60_000 + 100 - Date.now()));
    await session.sendText("/compact");
    await waitForTrace(tracePath, "manual_compaction_auth_pending", TIMEOUT);
    await session.sendLiteral("DRAFT_DURING_AUTH_BOUNDARY");
    await session.waitForText("DRAFT_DURING_AUTH_BOUNDARY", 1_000);
    if (outcome === "cancel") {
      await session.sendKeys("C-c");
      await session.waitForText("Compaction cancelled. Try /compact again when ready.", 3_000);
    } else {
      await session.waitForText("Compaction was not started. Check authentication and try /compact again.", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("/compact again");
      expect(scrollback).not.toContain("Your prompt is saved.");
    }
    expect(await session.captureFullScrollback()).toContain("DRAFT_DURING_AUTH_BOUNDARY");
    expect(readFileSync(historyPath, "utf8")).toBe(before);
    expect(gateway.requests).toHaveLength(2);
    await session.sendKeys("C-u");
    await selectEnvKeyCredential(session);
    expect(gateway.requests).toHaveLength(2);
    await session.sendText("Continue the original conversation without tools.");
    await session.waitForReplyAndTurnEnd("AUTH_BOUNDARY_RECOVERED", TIMEOUT);
    expect(gateway.requests).toHaveLength(3);
    expect(gateway.requests[2].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(readFileSync(historyPath, "utf8")).not.toContain('"kind":"compacted"');
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("context_compaction_enqueue");
    for (const secret of [LOGIN_TOKEN, ACQUIRED_LOGIN_TOKEN, ENV_TOKEN, "seeded-refresh-token", "acquired-refresh-token"]) expect(trace).not.toContain(secret);
  }, 90_000);
}

tmuxTest(
  "expired selected login preserves the prompt and avoids Gateway before explicit recovery",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-source-failure-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(REFRESH_RECOVERY_RESPONSE)]);
    oauth = startFakeOAuth(null);
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath);
    await session.waitForComposer(TIMEOUT);
    await selectFxLoginCredential(session);
    const oauthBaseline = oauth.requests.length;
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    const promptHead = "PRESERVE_CURSOR_";
    const promptTail = "AFTER_SELECTED_LOGIN_REFRESH_FAILURE";
    await session.sendLiteral(`${promptHead}${promptTail}`);
    for (let index = 0; index < promptTail.length; index += 1) {
      await session.sendKeys("Left");
    }
    await session.sendKeys("Enter");
    const failed = await session.waitForPane(
      (pane) =>
        pane.includes("fx login sign-in expired.") &&
        pane.includes("press enter to sign in again.") &&
        !pane.includes("Setup"),
      TIMEOUT,
    );
    expect(failed).toContain(`${promptHead}${promptTail}`);
    expect(failed).not.toContain(LOGIN_TOKEN);
    expect(failed).not.toContain(ENV_TOKEN);
    expect(gateway.requests).toHaveLength(0);
    expect(
      oauth.requests.slice(oauthBaseline).map((request) => `${request.method} ${request.path}`),
    ).toEqual(["GET /.well-known/openid-configuration", "POST /oauth/token"]);

    await session.sendKeys("C-u");
    await session.sendKeys("C-k");
    await selectEnvKeyCredential(session);
    await session.waitForText(REFRESH_RECOVERY_RESPONSE, TIMEOUT);

    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(gateway.requests[0].body).toContain(`${promptHead}${promptTail}`);

    const trace = readFileSync(tracePath, "utf8");
    for (const secret of [LOGIN_TOKEN, ENV_TOKEN, "seeded-refresh-token", "invalid_grant", "rejected"]) {
      expect(trace).not.toContain(secret);
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "an older fx's sign-in as another account pauses the chat until the person confirms, and it resumes without running its tool again",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-older-fx-account-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    writeFileSync(join(home, "notes.txt"), "OLDER_FX_NOTE_CONTENT\n");
    const accounts: Record<string, string> = {
      [`Bearer ${LOGIN_TOKEN}`]: "user_x",
      "Bearer older-fx-other-access": "user_y",
      [`Bearer ${ACQUIRED_LOGIN_TOKEN}`]: "user_x",
    };
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [{ id: "team_123", slug: "team-harness", name: "Team Harness" }],
      userinfo: (authorization) => (authorization ? accounts[authorization] ?? null : null),
    });
    const issuerUrl = oauth.issuerUrl;
    let chatRequests = 0;
    gateway = startDynamicFakeGateway((body) => {
      chatRequests += 1;
      if (!body.includes("OLDER_FX_NOTE_CONTENT")) {
        return fakeGatewayToolCall("call_read_notes", "read_file", { path: join(home!, "notes.txt") });
      }
      if (chatRequests === 2) {
        // An older fx signs in as another account while the tool's result is
        // on its way, and the gateway refuses the token this chat had.
        writeFileSync(join(home!, ".fx", "auth.json"), JSON.stringify({
          version: 1,
          issuer: issuerUrl,
          client_id: "test-client",
          access_token: "older-fx-other-access",
          refresh_token: "older-fx-other-refresh",
          expires_at_ms: Date.now() + 60 * 60 * 1000,
          scope: "openid",
          token_type: "Bearer",
          team_id: "team_other",
        }) + "\n", { mode: 0o600 });
        return new Response(JSON.stringify({ error: { message: "Invalid token", type: "authentication_error" } }), { status: 401 });
      }
      return fakeGatewayFinalText("OLDER_FX_RESUMED");
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "auth,input",
    });
    await session.waitForComposer(TIMEOUT);
    const prompt = "READ_NOTES_THEN_ANSWER";
    await session.sendText(prompt);
    // The chat stops before it sends with the other account's login, says
    // why, and fx opens the sign-in that confirms the person's account.
    const paused = await session.waitForPane(
      (pane) =>
        pane.includes("An older fx changed the login. Confirm your account to continue.") &&
        pane.includes("Team Harness"),
      TIMEOUT,
    );
    expect(await session.captureFullScrollback()).toContain(prompt);
    expect(paused).not.toContain("older-fx-other-access");
    expect(chatRequests).toBe(2);
    for (const request of gateway.requests) {
      expect(request.headers.get("authorization")).not.toBe("Bearer older-fx-other-access");
    }
    // The older fx keeps its login: the record holds its tokens and team.
    // This chat never learned its account (no renewal yet), so fx cannot
    // check it and asks instead.
    const record = JSON.parse(readFileSync(join(home, ".fx", "auth.json"), "utf8"));
    expect(record.refresh_token).toBe("older-fx-other-refresh");
    expect(record.team_id).toBe("team_other");

    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("OLDER_FX_RESUMED", TIMEOUT);
    expect(chatRequests).toBe(3);
    const resumed = gateway.requests[gateway.requests.length - 1]!;
    expect(resumed.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(resumed.body).toContain("OLDER_FX_NOTE_CONTENT");
    // The completed tool call goes out as it was before the pause: the
    // resumed request carries the call and its result as often as the
    // refused one did, so the tool did not run again.
    const refused = gateway.requests[gateway.requests.length - 2]!;
    const mentions = (body: string) => body.split("call_read_notes").length - 1;
    expect(mentions(refused.body)).toBeGreaterThan(0);
    expect(mentions(resumed.body)).toBe(mentions(refused.body));
    expect(resumed.body.split("OLDER_FX_NOTE_CONTENT").length).toBe(refused.body.split("OLDER_FX_NOTE_CONTENT").length);
    // The older fx's login is still its own after the person signed in here.
    expect(JSON.parse(readFileSync(join(home, ".fx", "auth.json"), "utf8")).refresh_token).toBe("older-fx-other-refresh");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "an issuer outage during the account check of a login an older fx renewed says the check failed, not a refresh, and Enter retries",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-older-fx-check-outage-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    let issuerDown = false;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [{ id: "team_123", slug: "team-harness", name: "Team Harness" }],
      userinfo: (authorization) =>
        issuerDown ? new Response("service unavailable", { status: 503 }) : authorization ? "user_x" : null,
    });
    const issuerUrl = oauth.issuerUrl;
    gateway = startFakeGateway([fakeGatewayFinalText("CHECK_OUTAGE_FIRST"), fakeGatewayFinalText("CHECK_OUTAGE_RETRIED")]);
    // Past its refresh deadline: the first prompt renews it, which learns its account.
    writeSeededFxLogin(home, Date.now() - 60_000, issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "auth,prompt",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("FIRST_PROMPT_LEARNS_ACCOUNT");
    await session.waitForReplyAndTurnEnd("CHECK_OUTAGE_FIRST", TIMEOUT);
    expect(JSON.parse(readFileSync(join(home, ".fx", "auth.json"), "utf8")).fx_account).toBe("user_x");
    const refreshesBefore = oauth.requests.filter((request) => request.path === "/oauth/token").length;

    // An older fx renews the login, and the issuer stops answering userinfo.
    writeFileSync(join(home, ".fx", "auth.json"), JSON.stringify({
      version: 1,
      issuer: issuerUrl,
      client_id: "test-client",
      access_token: "older-fx-same-access",
      refresh_token: "older-fx-same-refresh",
      expires_at_ms: Date.now() + 60 * 60 * 1000,
      scope: "openid",
      token_type: "Bearer",
      team_id: "team_123",
    }) + "\n", { mode: 0o600 });
    issuerDown = true;
    const prompt = "SECOND_PROMPT_DURING_OUTAGE";
    await session.sendText(prompt);
    const failed = await session.waitForPane(
      (pane) =>
        pane.includes("fx login could not check the account: the sign-in service did not answer.") &&
        pane.includes("press enter to retry. Your prompt is saved."),
      TIMEOUT,
    );
    expect(failed).not.toContain("credential refresh failed");
    expect(failed).not.toContain("An older fx changed the login");
    expect(gateway.requests).toHaveLength(1);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(refreshesBefore);

    issuerDown = false;
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("CHECK_OUTAGE_RETRIED", TIMEOUT);
    expect(gateway.requests).toHaveLength(2);
    expect(gateway.requests[1]!.headers.get("authorization")).toBe("Bearer older-fx-same-access");
    expect(gateway.requests[1]!.body).toContain(prompt);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(refreshesBefore);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "permanent fx login failure enters repair without retrying or losing the prompt",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-repair-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    const tapePath = join(home, "pending-activity.fxtape");
    const replayPath = join(home, "pending-activity-replay");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(REFRESH_RECOVERY_RESPONSE)]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      rejectRefreshGrant: true,
      tokenDelayMs: 5_000,
      teams: [{ id: "team_123", slug: "team-harness", name: "Team Harness" }],
    });
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TRACE_SCOPES: "auth,input",
      FX_RECORD: tapePath,
      FX_RECORD_INPUT: "1",
    });
    await session.waitForComposer(TIMEOUT);
    await waitForTrace(tracePath, "prompt credential prewarm start outcome=started", 1_000);
    const prompt = "PRESERVE_DURING_LOGIN_REPAIR";
    await session.sendText(prompt);
    await waitForTrace(tracePath, "event=pending_prompt_frame_committed", 1_000);
    // No model runs while the prompt waits for its sign-in refresh, so the row
    // says Working on the prompt's clock from Enter, never Thinking
    // (`src/core/output/turn_clock.zig` PromptClock).
    await session.waitForPane(
      (pane) => pane.includes(prompt) && /Working \(\d+s\)/.test(pane) && !pane.includes("Thinking"),
      1_000,
    );
    const responsiveDraft = "TERMINAL_RESPONSIVE_DURING_CREDENTIAL_REFRESH";
    await session.sendLiteral(responsiveDraft);
    await session.waitForPane(
      (pane) => pane.includes(responsiveDraft),
      1_000,
    );
    await session.sendKeys("C-u");
    await session.sendKeys("C-k");
    await session.waitForPane(
      (pane) => pane.includes("fx login sign-in expired.") && turnSettled(pane),
      TIMEOUT,
    );
    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);

    const frames = await readWholeTape(tapePath, TIMEOUT);
    const promptInput = frames.findIndex((frame) => frame.kind === 2 && frame.payload.includes(prompt));
    expect(promptInput).toBeGreaterThanOrEqual(0);
    const enter = frames.findIndex((frame, index) =>
      index > promptInput && frame.kind === 2 && frame.payload.equals(Buffer.from("\r"))
    );
    expect(enter).toBeGreaterThan(promptInput);
    const firstPaint = firstPaintAfter(frames, enter);
    expect(firstPaint).not.toBeNull();
    expect(firstPaint!.bytes.includes(prompt)).toBe(true);
    expect(firstPaint!.bytes.includes("Thinking")).toBe(false);

    const replay = await runFx(["replay", tapePath, "--frames-dir", replayPath]);
    expect(replay.code).toBe(0);
    const grids = readdirSync(join(replayPath, "frames"))
      .filter((name) => name.endsWith(".grid.txt"))
      .sort()
      .map((name) => readFileSync(join(replayPath, "frames", name), "utf8"));
    expect(grids.some((grid) => grid.includes("Thinking"))).toBe(false);
    const waitGrids = grids.filter((grid) => grid.includes("Working ("));
    expect(waitGrids.length).toBeGreaterThan(0);
    for (const grid of waitGrids) {
      const rows = grid.split("\n");
      const promptRow = rows.findIndex((row) => row.includes(prompt));
      expect(promptRow).toBeGreaterThanOrEqual(0);
      expect(rows.findIndex((row) => row.includes("Working ("))).toBe(promptRow + 2);
    }

    await session.sendKeys("Enter");
    await session.waitForText("Waiting for authorization", TIMEOUT);
    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);

    await session.waitForText("Team Harness", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText(REFRESH_RECOVERY_RESPONSE, TIMEOUT);
    const full = await session.captureFullScrollback();
    expect(full.match(/fx login sign-in expired\./g)).toHaveLength(1);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0]!.body).toContain(prompt);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "cancelled fx login repair allows a later explicit login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-cancelled-repair-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(REFRESH_RECOVERY_RESPONSE)]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      rejectRefreshGrant: true,
      tokenDelayMs: 5_000,
      teams: [{ id: "team_123", slug: "team-harness", name: "Team Harness" }],
    });
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    const prompt = "DO_NOT_REPLAY_AFTER_CANCELLED_REPAIR";
    await session.sendText(prompt);
    await session.waitForText("fx login sign-in expired.", TIMEOUT);
    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);

    await session.sendKeys("Enter");
    await session.waitForText("Waiting for authorization", TIMEOUT);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(1);
    await session.sendKeys("Escape");
    await session.waitForPane(
      (pane) => pane.includes(prompt) && !pane.includes("Waiting for authorization"),
      TIMEOUT,
    );
    await session.sendKeys("C-u");
    await session.sendKeys("C-k");
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("Waiting for authorization", TIMEOUT);

    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(2);
    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);
    await session.waitForText("Team Harness", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Team Harness", TIMEOUT);
    expect(gateway.requests).toHaveLength(0);

    await session.sendText("use the repaired fx login");
    await session.waitForText(REFRESH_RECOVERY_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0]!.headers.get("authorization")).toBe(
      `Bearer ${ACQUIRED_LOGIN_TOKEN}`,
    );
    expect(gateway.requests[0]!.body).not.toContain(prompt);
    expect(savedCredentialSource(home)).toBe("fx_login");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a refresh save failure keeps the saved login and starts no sign-in it cannot save",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-refresh-save-failure-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // fx moved the seeded login into the login store before it renews it:
    // the renewal's save fails on its tokens' file, which it cannot write.
    let credentialPath: string | null = null;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      tokenDelayMs: 5_000,
      beforeRefreshResponse() {
        credentialPath = fxLoginTokensPath(home!);
        chmodSync(credentialPath!, 0o400);
      },
    });
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    // The kept login's file is still read-only, so a new sign-in could not be saved either.
    await session.waitForText("fx login: Saved credential storage is unavailable. Check the saved credential, then retry.", TIMEOUT);

    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(0);
    // Both saves failed, the refreshed login's and the kept one's with the rotated token.
    expect(credentialPath).not.toBeNull();
    const saved = JSON.parse(readFileSync(credentialPath!, "utf8"));
    expect(saved.refresh_token).toBe("seeded-refresh-token");
    expect(saved.access_token).toBe(LOGIN_TOKEN);
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a rejected saved session is retired before a later explicit login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-rejected-session-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(REFRESH_RECOVERY_RESPONSE)]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      rejectRefreshGrant: true,
      tokenDelayMs: 5_000,
      teams: [{ id: "team_123", slug: "team-harness", name: "Team Harness" }],
    });
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("Waiting for authorization", TIMEOUT);

    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(1);
    await session.sendKeys("Escape");
    await session.waitForPane(
      (pane) => !pane.includes("Waiting for authorization"),
      TIMEOUT,
    );
    await session.sendKeys("C-u");
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("Waiting for authorization", TIMEOUT);

    expect(oauth.requests.filter((request) => request.grantType === "refresh_token")).toHaveLength(1);
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(2);
    await session.waitForText("Team Harness", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Team Harness", TIMEOUT);
    expect(savedCredentialSource(home)).toBe("fx_login");

    await session.sendText("use the repaired login after retiring the rejected token");
    await session.waitForText(REFRESH_RECOVERY_RESPONSE, TIMEOUT);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0]!.headers.get("authorization")).toBe(
      `Bearer ${ACQUIRED_LOGIN_TOKEN}`,
    );
    expect(gateway.requests[0]!.headers.get("authorization")).not.toBe(
      `Bearer ${ENV_TOKEN}`,
    );
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "prompt refresh replaces an expired public catalog with the selected team catalog",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-refresh-team-models-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([fakeGatewayFinalText(REFRESH_RECOVERY_RESPONSE)], {
      models(request) {
        const teamId = new URL(request.url).searchParams.get("teamId");
        const authenticated =
          request.headers.get("authorization") === `Bearer ${ACQUIRED_LOGIN_TOKEN}` &&
          teamId === "team_123";
        return [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          ...(authenticated
            ? [{ id: "private/blue-hornbill", type: "language", tags: ["tool-use"] }]
            : []),
        ];
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl, "team_123");

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      tracePath,
      {
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_MODELS_URL: undefined,
        FX_TRACE_SCOPES: "auth,prompt,catalog",
      },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();

    await session.sendText("refresh login and answer");
    await session.waitForReplyAndTurnEnd(REFRESH_RECOVERY_RESPONSE, TIMEOUT);
    await waitForModelRequestCount(gateway, 2);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(gateway.requests[0].headers.get("x-vercel-ai-gateway-team")).toBe("team_123");

    await session.sendText("/model");
    await session.waitForPane(
      (pane) =>
        pane.includes("private/blue-hornbill") &&
        !pane.includes("Authenticated model catalog loaded."),
      TIMEOUT,
    );
    const refreshedCatalogRequest = gateway.modelRequests[1];
    expect(refreshedCatalogRequest.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
    expect(refreshedCatalogRequest.headers.get("x-vercel-ai-gateway-team")).toBeNull();
    expect(new URL(refreshedCatalogRequest.url).searchParams.get("teamId")).toBe("team_123");
    expect(gateway.modelRequests).toHaveLength(2);

    const trace = readFileSync(tracePath, "utf8");
    const catalogEvents = trace.split("\n").filter((line) =>
      line.includes("[catalog] event=model_catalog_load ")
    );
    expect(catalogEvents).toHaveLength(2);
    expect(catalogEvents[0]).toContain("public_only_reason=fx_login_refresh_required");
    expect(catalogEvents[1]).toContain(
      "requested_access=authenticated credential_source=fx_login effective_access=authenticated",
    );
    for (const secret of [
      LOGIN_TOKEN,
      ACQUIRED_LOGIN_TOKEN,
      "seeded-refresh-token",
      "acquired-refresh-token",
      "team_123",
      "example-internal-team",
    ]) {
      expect(trace).not.toContain(secret);
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "expired saved login prewarms credentials while model discovery stays anonymous",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-expired-models-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      undefined,
      { AI_GATEWAY_API_KEY: undefined },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    await waitForOAuthRequestCount(oauth, 2);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[0].headers.get("x-vercel-ai-gateway-team")).toBeNull();

    await session.sendText("/model");
    await session.waitForPane(
      (pane) =>
        pane.includes(FAKE_GATEWAY_MODEL) &&
        pane.includes("Vercel sign-in must refresh before team-private models can load.") &&
        pane.includes("esc close"),
      TIMEOUT,
    );

    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(gateway.requests).toHaveLength(0);
    expect(gateway.modelRequests).toHaveLength(1);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "ready team catalog downgrades after fx login expiry and refresh failure",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-ready-catalog-expiry-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models(request) {
        const teamId = new URL(request.url).searchParams.get("teamId");
        const authenticated =
          request.headers.get("authorization") === `Bearer ${LOGIN_TOKEN}` &&
          teamId === "team_123";
        return [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          ...(authenticated
            ? [{ id: "private/blue-hornbill", type: "language", tags: ["tool-use"] }]
            : []),
        ];
      },
    });
    oauth = startFakeOAuth(null);
    writeSeededFxLogin(home, Date.now() + 65_000, oauth.issuerUrl, "team_123");

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      tracePath,
      {
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_MODELS_URL: undefined,
        FX_TRACE_SCOPES: "auth,prompt,catalog",
      },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
    expect(new URL(gateway.modelRequests[0].url).searchParams.get("teamId")).toBe("team_123");

    await Bun.sleep(6_000);
    await session.sendText("/model");
    await waitForModelRequestCount(gateway, 2);
    const expiredPane = await session.waitForPane(
      (pane) =>
        pane.includes(FAKE_GATEWAY_MODEL) &&
        pane.includes("Vercel sign-in must refresh before team-private models can load.") &&
        !pane.includes("private/blue-hornbill"),
      TIMEOUT,
    );
    expect(expiredPane).not.toContain("private/blue-hornbill");
    expect(gateway.modelRequests[1].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[1].headers.get("x-vercel-ai-gateway-team")).toBeNull();

    await session.sendKeys("Escape");
    await session.waitForPane(
      (pane) => !/^Models\s/m.test(pane) && !pane.includes("esc close"),
      TIMEOUT,
    );
    await session.waitForComposer(TIMEOUT);
    const blockedPrompt = "refresh the expired team login";
    await session.sendText(blockedPrompt);
    await session.waitForPane(
      (pane) =>
        pane.includes(blockedPrompt) &&
        pane.includes("fx login sign-in expired.") &&
        pane.includes("press enter to sign in again.") &&
        !pane.includes("Model provider"),
      TIMEOUT,
    );
    expect(gateway.requests).toHaveLength(0);

    await session.sendKeys("C-u");
    await session.sendText("/model");
    const failedPane = await session.waitForPane(
      (pane) =>
        pane.includes(FAKE_GATEWAY_MODEL) &&
        pane.includes("Vercel sign-in refresh failed; using the public model catalog.") &&
        !pane.includes("private/blue-hornbill"),
      TIMEOUT,
    );
    expect(failedPane).not.toContain("private/blue-hornbill");
    expect(gateway.modelRequests).toHaveLength(2);

    const trace = readFileSync(tracePath, "utf8");
    const catalogEvents = trace.split("\n").filter((line) =>
      line.includes("[catalog] event=model_catalog_load ")
    );
    expect(catalogEvents).toHaveLength(2);
    expect(catalogEvents[0]).toContain(
      "requested_access=authenticated credential_source=fx_login effective_access=authenticated",
    );
    expect(catalogEvents[1]).toContain("public_only_reason=fx_login_refresh_required");
    for (const secret of [LOGIN_TOKEN, "seeded-refresh-token", "team_123"]) {
      expect(trace).not.toContain(secret);
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "an immediately expired refresh keeps the login with the rotated token and keeps model discovery anonymous",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-expired-refresh-models-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 0);
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      tracePath,
      {
        AI_GATEWAY_API_KEY: undefined,
        FX_TRACE_SCOPES: "auth,prompt,catalog",
      },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[0].headers.get("x-vercel-ai-gateway-team")).toBeNull();

    const firstPrompt = "prompt blocked by an immediately expired refresh";
    await session.sendText(firstPrompt);
    // A lifetime of zero is no usable reply, so the refresh failed for now
    // and the login keeps the token the issuer rotated.
    const firstFailure = await session.waitForPane(
      (pane) =>
        pane.includes(firstPrompt) &&
        pane.includes("fx login credential refresh failed.") &&
        pane.includes("press enter to retry.") &&
        !pane.includes("Model provider"),
      TIMEOUT,
    );
    expect(firstFailure).not.toContain("Choose another source");
    expect(firstFailure).not.toContain("sign in again");
    expect(gateway.requests).toHaveLength(0);
    expect(gateway.modelRequests).toHaveLength(1);
    const kept = storedFxLogin(home);
    expect(kept?.refresh_token).toBe("acquired-refresh-token");
    expect(kept?.access_token).toBe(LOGIN_TOKEN);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);

    await session.sendKeys("C-u");
    await session.sendText("/model");
    await session.waitForPane(
      (pane) =>
        pane.includes("Vercel sign-in refresh failed; using the public model catalog.") &&
        pane.includes("esc close"),
      TIMEOUT,
    );
    expect(gateway.modelRequests).toHaveLength(1);
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("esc close"), TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(gateway.requests).toHaveLength(0);
    expect(gateway.modelRequests).toHaveLength(1);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(oauth.requests.every((request) => request.authorization === null)).toBe(true);

    const trace = readFileSync(tracePath, "utf8");
    const catalogEvents = trace.split("\n").filter((line) =>
      line.includes("[catalog] event=model_catalog_load ")
    );
    expect(catalogEvents).toHaveLength(1);
    expect(catalogEvents[0]).toContain(
      "requested_access=public_only credential_source=fx_login effective_access=public_only public_only_reason=fx_login_refresh_required anonymous_fallback=false outcome=loaded failure_category=none http_status=none retryable=none",
    );
    for (const secret of [
      LOGIN_TOKEN,
      ENV_TOKEN,
      ACQUIRED_LOGIN_TOKEN,
      "seeded-refresh-token",
      "acquired-refresh-token",
      oauth.providerDetail,
      "team_123",
      "vercel-labs",
    ]) {
      expect(trace).not.toContain(secret);
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "expired saved login refreshes credits and the selected team catalog",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-expired-credits-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
    creditsGateway = startFakeCreditsGateway();
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl, "team_123");

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      undefined,
      {
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_MODELS_URL: undefined,
        FX_TEST_GATEWAY_CREDITS_URL: creditsGateway.url,
      },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    await waitForOAuthRequestCount(oauth, 2);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();
    expect(creditsGateway.requests).toEqual([]);

    await session.sendText("/credits");
    await session.waitForText("» credits: balance=42", TIMEOUT);

    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    // /credits, and the Token Pass check the renewed login starts: both
    // with the renewed token.
    await waitForCreditsRequests(creditsGateway, 2);
    const renewed = { method: "GET", path: "/v1/credits", authorization: `Bearer ${ACQUIRED_LOGIN_TOKEN}` };
    expect(creditsGateway.requests).toEqual([renewed, renewed]);
    await waitForModelRequestCount(gateway, 2);
    expect(gateway.modelRequests).toHaveLength(2);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[1].headers.get("authorization")).toBe(
      `Bearer ${ACQUIRED_LOGIN_TOKEN}`,
    );
    expect(new URL(gateway.modelRequests[1].url).searchParams.get("teamId")).toBe("team_123");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "/credits renews a login that falls due without holding the terminal",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-credits-renewal-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // A renewal on the input loop would hold the terminal this long.
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { tokenDelayMs: 3_000 });
    creditsGateway = startFakeCreditsGateway();
    // fx renews an fx login one minute before it expires, so this one is
    // current at launch and falls due a few seconds later.
    const refreshDueAt = Date.now() + 5_000;
    writeSeededFxLogin(home, refreshDueAt + 60_000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_CREDITS_URL: creditsGateway.url,
    });
    await session.waitForComposer(TIMEOUT);
    await Bun.sleep(Math.max(0, refreshDueAt - Date.now()) + 250);

    await session.sendText("/credits");
    const draft = "TYPING_WHILE_CREDITS_RENEW";
    await session.sendLiteral(draft);
    await session.waitForPane((pane) => pane.includes(draft), 1_000);
    await session.sendKeys("C-u");
    await session.sendKeys("C-k");

    await session.waitForText("» credits: balance=42", TIMEOUT);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(1);
    // The Token Pass check at launch, with the login that was current
    // then, and /credits with the renewed one.
    await waitForCreditsRequests(creditsGateway, 2);
    expect(creditsGateway.requests).toEqual([
      { method: "GET", path: "/v1/credits", authorization: `Bearer ${LOGIN_TOKEN}` },
      { method: "GET", path: "/v1/credits", authorization: `Bearer ${ACQUIRED_LOGIN_TOKEN}` },
    ]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a team list larger than an OAuth response still opens the team picker",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-provider-large-team-list-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // About 95 KiB of teams, past the 64 KiB OAuth response limit.
    const padding = Array.from({ length: 300 }, (_, n) => ({
      id: `team_pad_${n}`,
      slug: `padding-team-${n}`,
      name: `Padding team ${n} ` + "x".repeat(240),
    }));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_123", slug: "example-internal-team", name: "Example Internal Team" },
        ...padding,
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      // The /provider team column lists teams by slug.
      (pane) => pane.includes("example-internal-team"),
      TIMEOUT,
    );
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "closing /provider while its team list loads drops the late list",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-provider-team-list-close-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teamsDelayMs: 3_000,
      teams: [{ id: "team_123", slug: "example-internal-team", name: "Example Internal Team" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      FX_TRACE_SCOPES: "auth,provider",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("loading teams...", 1_000);

    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("loading teams..."), 1_000);
    // Wait until the delayed team list is dropped, then confirm the pane stays
    // steady without reopening the picker.
    const settledPane = await session.waitForSteadyPane(
      () =>
        existsSync(tracePath) &&
        readFileSync(tracePath, "utf8").includes("team list dropped reason=picker_moved"),
      TIMEOUT,
    );
    expect(settledPane).not.toContain("Vercel team · Search:");
    expect(oauth.requests.filter((request) => request.path === "/v2/teams")).toHaveLength(1);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

for (const reply of ["a team list", "a failed team list"] as const) {
  tmuxTest(
    `${reply} that arrives after /provider vercel became /provider google leaves Google's methods and the provider alone`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-provider-team-list-other-provider-"));
      stderrPath = join(home, "stderr.log");
      const tracePath = join(home, "trace.log");
      const settingsPath = join(home, ".fx", "settings.json");
      writeFileSync(stderrPath, "");
      gateway = startFakeGateway([]);
      let release: () => void = () => {};
      const held = new Promise<void>((resolve) => (release = resolve));
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
        teamsGate: held,
        ...(reply === "a team list"
          ? { teams: [{ id: "team_123", slug: "example-internal-team", name: "Example Internal Team" }] }
          : { teamsStatus: 500 }),
      });
      writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
      const teamCalls = () => oauth!.requests.filter((request) => request.path === "/v2/teams").length;
      const providerSetting = () =>
        existsSync(settingsPath) ? JSON.parse(readFileSync(settingsPath, "utf8")).provider : undefined;

      try {
        session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
          FX_TRACE_SCOPES: "auth,provider",
        });
        await session.waitForComposer(TIMEOUT);
        const providerBefore = providerSetting();
        await openProviderPicker(session);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => teamCalls() === 1 && pane.includes("loading teams..."), TIMEOUT);

        // The person names Google while the Vercel team list still loads.
        for (let i = 0; i < "vercel ".length; i += 1) await session.sendKeys("BSpace");
        await session.sendLiteral("google ");
        // The loading line stands under Google's method column, after the space.
        const googleMethodColumn = new RegExp(`^ {${"┃ /provider google ".length}}loading teams\\.\\.\\.$`, "m");
        await session.waitForPane((pane) => googleMethodColumn.test(pane), TIMEOUT);

        release();
        await session.waitForPane(
          (pane) =>
            readFileSync(tracePath, "utf8").includes("team list dropped reason=picker_moved") &&
            pane.includes("plan") &&
            pane.includes("api-key") &&
            !pane.includes("loading teams..."),
          TIMEOUT,
        );
        const pane = await session.capturePane();
        expect(pane).toContain("/provider google");
        expect(pane).not.toContain("google oauth");
        expect(pane).not.toContain("No matching sign-in methods");
        expect(providerSetting()).toBe(providerBefore);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        release();
      }
    },
    60_000,
  );
}

tmuxTest(
  "leaving /login while its team list loads redraws the provider rows when the late list is dropped, with no key",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-provider-team-list-redraw-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teamsDelayMs: 2_000,
      teams: [{ id: "team_123", slug: "example-internal-team", name: "Example Internal Team" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("loading teams...", TIMEOUT);

    // Left leaves the team column before its list arrives. No other key is
    // sent: the late list is dropped, and the provider rows replace the
    // loading line on their own.
    await session.sendKeys("Left");
    await session.waitForPane(
      (pane) =>
        pane.includes("vercel") &&
        pane.includes("codex") &&
        pane.includes("grok") &&
        !pane.includes("loading teams..."),
      TIMEOUT,
    );
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "a /provider picker opened while the setup hub's team list loads redraws its rows when that list drops, with no key",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-provider-hub-team-redraw-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    let teamCalls = 0;
    let release: () => void = () => {};
    const held = new Promise<void>((resolve) => (release = resolve));
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      // Call 1 answers the sign-in's team list; call 2 is the hub's Change team
      // list, which waits until the test releases it.
      teamsFor: async () => {
        teamCalls += 1;
        if (teamCalls === 2) await held;
        return [
          { id: "team_123", slug: "vercel-labs", name: "Vercel Labs" },
          { id: "team_456", slug: "other-team", name: "Other Team" },
        ];
      },
    });

    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
      await session.waitForComposer(TIMEOUT);
      await openProviderPicker(session);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => pane.includes("Vercel team · Search:") && pane.includes("Other Team"),
        TIMEOUT,
      );
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => /^› Vercel team/m.test(pane) && pane.includes("Connections"), TIMEOUT);

      // Enter on the hub's Vercel team starts the Change team list, which is held.
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => teamCalls === 2 && pane.includes("loading teams..."), TIMEOUT);

      // Esc closes the hub. The picker is opened while its list still loads.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Connections"), TIMEOUT);
      await session.sendLiteral("/provider ");
      await session.waitForText("loading teams...", TIMEOUT);

      // Release the list. No key is sent: the drop alone must redraw the rows.
      release();
      await session.waitForPane(
        (pane) =>
          pane.includes("vercel") &&
          pane.includes("codex") &&
          pane.includes("grok") &&
          !pane.includes("loading teams..."),
        TIMEOUT,
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      release();
    }
  },
  60_000,
);

tmuxTest(
  "keys in /login while its team list loads act on no row and fx keeps running",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-provider-team-list-keys-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teamsDelayMs: 15_000,
      teams: [{ id: "team_123", slug: "example-internal-team", name: "Example Internal Team" }],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      FX_TRACE_SCOPES: "auth,provider",
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane(
      (pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("oauth") && pane.includes("api-key"),
      TIMEOUT,
    );
    await session.sendKeys("Enter");
    await session.waitForText("loading teams...", TIMEOUT);

    // Back in the provider column while the teams still load, the status line
    // is not a row: Space and the arrows open nothing, even with its text typed
    // by hand, and Tab writes nothing. fx reads keys in order, so a marker
    // typed after them shows only once they were all handled.
    const crashed = () => readFileSync(stderrPath, "utf8").includes("panic");
    await session.sendKeys("Left");
    await session.sendLiteral("loading teams...");
    await session.waitForText("login loading teams...", TIMEOUT);
    await session.sendKeys("Space");
    await session.sendKeys("Down");
    await session.sendKeys("Up");
    await session.sendLiteral("Z");
    await session.waitForPane((pane) => pane.includes("login loading teams... Z") || crashed(), TIMEOUT);
    expect(readFileSync(stderrPath, "utf8")).not.toContain("panic");

    // Remove the typed text but keep the picker open on the loading teams.
    for (let i = 0; i < "loading teams... Z".length; i += 1) await session.sendKeys("BSpace");
    await session.waitForPane(
      (pane) => !pane.includes("login loading teams") && pane.includes("loading teams..."),
      TIMEOUT,
    );
    await session.sendKeys("Tab");
    await session.sendLiteral("Z");
    await session.waitForPane((pane) => /\/login (loading teams\.\.\.)?Z/.test(pane), TIMEOUT);
    expect(await session.capturePane()).toContain("/login Z");

    await session.sendKeys("Escape");
    await session.sendKeys("C-u");
    await session.waitForComposer(TIMEOUT);
    // Each ignored key names itself in the trace, so a dropped key is visible.
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("provider picker ignored navigate reason=loading_teams");
    expect(trace).toContain("provider picker ignored tab reason=loading_teams");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "/credits with a login that needs a new sign-in says so",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-credits-renewal-rejected-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    // The issuer rejects every refresh grant.
    oauth = startFakeOAuth(null);
    creditsGateway = startFakeCreditsGateway();
    // Current at launch, so nothing renews it before /credits; due a few
    // seconds later.
    const refreshDueAt = Date.now() + 5_000;
    writeSeededFxLogin(home, refreshDueAt + 60_000, oauth.issuerUrl, "team_123");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_CREDITS_URL: creditsGateway.url,
    });
    await session.waitForComposer(TIMEOUT);
    // The Token Pass check at launch uses the login while it is current.
    await waitForCreditsRequests(creditsGateway, 1);
    await Bun.sleep(Math.max(0, refreshDueAt - Date.now()) + 250);

    await session.sendText("/credits");
    await session.waitForText("Your sign-in has expired. Run /login, then check credits again.", TIMEOUT);
    // /credits sends nothing with the expired login.
    expect(creditsGateway.requests).toEqual([
      { method: "GET", path: "/v1/credits", authorization: `Bearer ${LOGIN_TOKEN}` },
    ]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "expired login refresh failure keeps one anonymous catalog request and blocks credits",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-expired-startup-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(null);
    creditsGateway = startFakeCreditsGateway();
    writeSeededFxLogin(home, Date.now() - 60_000, oauth.issuerUrl);

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      undefined,
      {
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_CREDITS_URL: creditsGateway.url,
      },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    await waitForOAuthRequestCount(oauth, 2);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[0].headers.get("x-vercel-ai-gateway-team")).toBeNull();
    expect(creditsGateway.requests).toEqual([]);

    await session.sendText("/credits");
    const failed = await session.waitForPane(
      (pane) =>
        pane.includes("fx login sign-in expired.") &&
        pane.includes("press enter to sign in again.") &&
        pane.includes("/credits"),
      TIMEOUT,
    );

    expect(failed).toContain("/credits");
    expect(gateway.requests).toHaveLength(0);
    expect(gateway.modelRequests).toHaveLength(1);
    expect(creditsGateway.requests).toHaveLength(0);
    expect(oauth.requests.map((request) => `${request.method} ${request.path}`)).toEqual([
      "GET /.well-known/openid-configuration",
      "POST /oauth/token",
    ]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "model discovery remains available before login",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-models-before-login-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);

    session = await startFx(
      home,
      stderrPath,
      gateway,
      oauth.issuerUrl,
      undefined,
      { AI_GATEWAY_API_KEY: undefined },
    );
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);

    await session.sendText("/model");
    const pane = await session.waitForPane(
      (text) =>
        text.includes(FAKE_GATEWAY_MODEL) &&
        text.includes("Using the public model catalog; sign in or use an API key for team-private models."),
      TIMEOUT,
    );
    expect(pane).toContain(FAKE_GATEWAY_MODEL);
    expect(pane).toContain("Using the public model catalog; sign in or use an API key for team-private models.");

    expect(gateway.requests).toHaveLength(0);
    expect(gateway.modelRequests).toHaveLength(1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[0].headers.get("x-vercel-ai-gateway-team")).toBeNull();
    expect(oauth.requests).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "rejected catalog credential renders the degraded public fallback notice",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-populated-catalog-fallback-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models(request) {
        if (request.headers.get("authorization")) {
          return new Response("rejected catalog credential", { status: 401 });
        }
        return [{ id: FAKE_GATEWAY_MODEL, tags: ["tool-use"] }];
      },
    });

    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 2);

    await session.sendText("/model");
    const pane = await session.waitForPane(
      (text) =>
        text.includes(FAKE_GATEWAY_MODEL) &&
        text.includes("Your Gateway credential was rejected; using the public model catalog."),
      TIMEOUT,
    );
    expect(pane).toContain(FAKE_GATEWAY_MODEL);
    expect(pane).toContain("Your Gateway credential was rejected; using the public model catalog.");

    expect(gateway.modelRequests).toHaveLength(2);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
    expect(gateway.modelRequests[1].headers.get("authorization")).toBeNull();
    expect(gateway.modelRequests[1].headers.get("x-vercel-ai-gateway-team")).toBeNull();
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

for (const scenario of [
  {
    name: "ordinary public empty catalog",
    authenticated: false,
    status: "Using the public model catalog; sign in or use an API key for team-private models.",
  },
  {
    name: "rejected credential empty fallback catalog",
    authenticated: true,
    status: "Your Gateway credential was rejected; using the public model catalog.",
  },
]) {
  tmuxTest(
    `empty model menu renders the ${scenario.name} status`,
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-auth-empty-catalog-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      gateway = startFakeGateway([], {
        models(request) {
          if (scenario.authenticated && request.headers.get("authorization")) {
            return new Response("rejected catalog credential", { status: 401 });
          }
          return [];
        },
      });

      session = await startFx(
        home,
        stderrPath,
        gateway,
        undefined,
        undefined,
        scenario.authenticated ? {} : { AI_GATEWAY_API_KEY: undefined },
      );
      await session.waitForComposer(TIMEOUT);
      await waitForModelRequestCount(gateway, scenario.authenticated ? 2 : 1);

      await session.sendText("/model");
      const pane = await session.waitForPane(
        (text) => text.includes("No models.") && text.includes(scenario.status),
        TIMEOUT,
      );
      expect(pane).toContain("No models.");
      expect(pane).toContain(scenario.status);

      expect(gateway.modelRequests).toHaveLength(scenario.authenticated ? 2 : 1);
      if (scenario.authenticated) {
        expect(gateway.modelRequests[0].headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
      }
      const publicRequest = gateway.modelRequests.at(-1)!;
      expect(publicRequest.headers.get("authorization")).toBeNull();
      expect(publicRequest.headers.get("x-vercel-ai-gateway-team")).toBeNull();
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

for (const provider of ["codex", "grok"] as const) {
  test(`${provider} sends its pinned client version and keeps no version cache`, async () => {
    home = mkdtempSync(join(tmpdir(), `fx-${provider}-pinned-version-`));
    const chatgpt = provider === "codex" ? startFakeChatGptOAuth() : undefined;
    const grok = provider === "grok" ? startFakeGrokOAuth() : undefined;
    const model = provider === "codex" ? "gpt-5.6-luna" : "grok-4.20";
    const codexVersions: Array<string | null> = [];
    const codexCatalog = chatgpt
      ? Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          codexVersions.push(new URL(request.url).searchParams.get("client_version"));
          return fetch(`${chatgpt.baseUrl}/chatgpt/models`);
        },
      })
      : undefined;
    try {
      if (chatgpt) writeSeededChatGptLogin(home);
      else writeSeededGrokLogin(home, grok!.initialAccessToken);
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
        provider, models: { [provider]: model },
      }), { mode: 0o600 });
      const env = {
        HOME: home,
        PATH: "/usr/bin:/bin",
        FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        ...(chatgpt?.env ?? grok!.env),
        ...(codexCatalog ? { FX_TEST_OPENAI_CODEX_MODELS_URL: `http://127.0.0.1:${codexCatalog.port}/models` } : {}),
      };

      const listed = await runFx(["models", "--json"], { env, timeoutMs: 8000 });
      expect(listed.code, listed.stderr).toBe(0);
      expect(JSON.parse(listed.stdout).models.map((entry: { id: string }) => entry.id)).toContain(model);
      expect(listed.stderr).toBe("");

      const asked = await runFx(["ask", "--json", "--auto", "--no-save", "Reply briefly."], { env, timeoutMs: 8000 });
      expect(asked.code, asked.stderr).toBe(0);
      expect(asked.stdout).toContain(provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE");

      const pinned = pinnedClientVersions[provider];
      if (provider === "codex") {
        expect(codexVersions.length).toBeGreaterThan(0);
        expect(new Set(codexVersions)).toEqual(new Set([pinned]));
      } else {
        const versioned = grok!.requests.filter((request) => request.path === "/v1/models" || request.path === "/v1/responses");
        expect(versioned.map((request) => request.path)).toEqual(expect.arrayContaining(["/v1/models", "/v1/responses"]));
        for (const request of versioned) expect(request.clientVersion).toBe(pinned);
        const modalityRequests = grok!.requests.filter((request) => request.path === "/v1/language-models");
        expect(modalityRequests.length).toBeGreaterThan(0);
        for (const request of modalityRequests) expect(request.clientVersion).toBeNull();
      }
      expect(existsSync(join(home, ".fx", "provider-versions"))).toBe(false);
    } finally {
      chatgpt?.stop();
      grok?.stop();
      codexCatalog?.stop(true);
    }
  }, 30_000);
}

for (const provider of ["codex", "grok"] as const) {
  for (const outcome of ["success", "failure", "cancel"] as const) {
    tmuxTest(`provider preparation keeps input responsive through ${provider} ${outcome}`, async () => {
      home = mkdtempSync(join(tmpdir(), "fx-provider-preparation-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      gateway = startFakeGateway([fakeGatewayFinalText("PREPARATION_GATEWAY_RECOVERY")]);
      let entered = 0;
      let release!: () => void;
      const held = new Promise<void>((resolve) => { release = resolve; });
      const modelsResponse = async () => {
        entered++;
        if (entered !== 1) return;
        await held;
        if (outcome === "failure") return new Response("unavailable", { status: 503 });
      };
      chatgptOauth = startFakeChatGptOAuth({ modelsResponse });
      const grok = startFakeGrokOAuth({ modelsResponse });
      try {
        writeSeededChatGptLogin(home, chatgptOauth.accessToken);
        writeSeededGrokLogin(home, grok.initialAccessToken);
        const settingsPath = join(home, ".fx", "settings.json");
        writeFileSync(settingsPath, JSON.stringify({ provider: "gateway", models: { gateway: FAKE_GATEWAY_MODEL } }));
        session = await startFx(home, stderrPath, gateway, undefined, join(home, "trace.log"), {
          ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined, FX_SOUND: "0", FX_TRACE_SCOPES: "auth,prompt,input,provider",
        });
        await session.waitForComposer(TIMEOUT);
        await openProviderPicker(session);
        await session.sendLiteral(provider);
        await session.sendKeys("Enter");
        await session.waitForPane(() => entered === 1, 5000);
        await session.sendLiteral("retained café 日本語");
        await session.waitForText("retained café 日本語", 1500);
        await session.resizeWindow(88, 24);
        expect(await session.capturePane()).toContain("retained café 日本語");
        expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("gateway");
        const direct = provider === "codex" ? chatgptOauth : grok;
        const responsePath = provider === "codex" ? "/chatgpt/responses" : "/v1/responses";
        const responses = () => direct.requests.filter((request) => request.path === responsePath);
        if (outcome === "cancel") {
          await session.sendKeys("C-c");
          await session.waitForText("Provider preparation cancelled.", 1500);
          expect(await session.capturePane()).toContain("retained café 日本語");
          release();
          await Bun.sleep(100);
          expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("gateway");
          expect(responses()).toHaveLength(0);
          await session.sendKeys("C-u");
          await openProviderPicker(session);
          await session.sendLiteral(provider);
          await session.sendKeys("Enter");
          await session.waitForText(`Switched to ${provider === "codex" ? "Codex" : "Grok"} subscription`, TIMEOUT);
        } else {
          await session.sendKeys("Enter");
          await session.waitForPane(() => readFileSync(join(home!, "trace.log"), "utf8").includes("pending_prompt_adopted"), 3000);
          expect(gateway.requests).toHaveLength(0);
          expect(responses()).toHaveLength(0);
          release();
          if (outcome === "success") {
            await session.waitForText(provider === "codex" ? "CHATGPT_DIRECT_RESPONSE" : "GROK_DIRECT_RESPONSE", TIMEOUT);
            expect(responses()).toHaveLength(1);
            expect(responses()[0]!.body).toContain("retained café 日本語");
            expect(gateway.requests).toHaveLength(0);
            expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe(provider);
          } else {
            // The notice names the provider and the status it answered.
            await session.waitForPane((pane) => collapsedText(pane).includes(
              `${provider === "codex" ? "Codex" : "Grok"} subscription did not answer (HTTP 503), so fx could not load its model list. Try again in a moment. Still using Vercel AI Gateway.`,
            ), TIMEOUT);
            expect(gateway.requests).toHaveLength(0);
            expect(responses()).toHaveLength(0);
            expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("gateway");
            await session.sendKeys("Enter");
            await session.waitForText("PREPARATION_GATEWAY_RECOVERY", TIMEOUT);
            expect(gateway.requests).toHaveLength(1);
            expect(JSON.stringify(gateway.requests[0]!.body)).toContain("retained café 日本語");
          }
        }
        const scrollback = await session.captureFullScrollbackEscapes();
        expect(scrollback).not.toContain(chatgptOauth.accessToken);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session.sendText("/quit");
        await session.waitForSessionEnd(3000);
        session = null;
      } finally {
        release();
        grok.stop();
      }
    }, TIMEOUT);
  }
}

tmuxTest("provider preparation does not delay double Ctrl+C shutdown", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-provider-preparation-exit-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  let entered = false;
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  chatgptOauth = startFakeChatGptOAuth({ modelsResponse: async () => { entered = true; await held; } });
  try {
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    session = await startFx(home, stderrPath, gateway, undefined, undefined, { ...chatgptOauth.env, FX_SOUND: "0" });
    await session.waitForComposer(TIMEOUT);
    await openProviderPicker(session);
    await session.sendLiteral("codex");
    await session.sendKeys("Enter");
    await session.waitForPane(() => entered, 5000);
    await session.sendKeys("C-c");
    await session.sendKeys("C-c");
    await session.waitForSessionEnd(1500);
    session = null;
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    release();
  }
}, TIMEOUT);

for (const outcome of ["cancel", "failure"] as const) {
  tmuxTest(`provider preparation validates Vercel team before saving through ${outcome}`, async () => {
    home = mkdtempSync(join(tmpdir(), "fx-team-preparation-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    let entered = 0;
    let release!: () => void;
    const held = new Promise<void>((resolve) => { release = resolve; });
    // Request 1 is the team check when the list loads; request 2 is the pick's.
    gateway = startFakeGateway([fakeGatewayFinalText("TEAM_PREPARATION_OK")], { models: async () => {
      entered++;
      if (entered === 2) {
        await held;
        if (outcome === "failure") return new Response("unavailable", { status: 503 });
      }
      return [FAKE_GATEWAY_MODEL, "openai/gpt-5.6-sol"].map((id) => ({ id, type: "language", tags: ["tool-use"] }));
    } });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
      teams: [{ id: "team_next", slug: "next-team", name: "Next Team" }],
    });
    chatgptOauth = startFakeChatGptOAuth();
    writeKeyedSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_previous");
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    const settingsPath = join(home, ".fx", "settings.json");
    writeFileSync(settingsPath, JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol", gateway: "openai/gpt-5.6-sol" } }));
    const beforeAuth = fxLoginStoreSnapshot(home);
    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, { ...chatgptOauth.env, FX_MODEL: undefined, FX_SOUND: "0" });
      await session.waitForComposer(TIMEOUT);
      const chooseTeam = async () => {
        await session!.sendKeys("C-u");
        await openProviderPicker(session!);
        await session!.sendLiteral("vercel");
        await session!.sendKeys("Enter");
        await session!.waitForText("oauth", TIMEOUT);
        await session!.sendKeys("Enter");
        await session!.waitForText("next-team", TIMEOUT);
        await session!.sendKeys("Enter");
      };
      await chooseTeam();
      await session.waitForPane(() => entered === 2, 5000);
      await session.sendLiteral("team draft");
      await session.waitForText("team draft", 1500);
      expect(fxLoginStoreSnapshot(home)).toEqual(beforeAuth);
      if (outcome === "cancel") {
        await session.sendKeys("C-c");
        await session.waitForText("Provider preparation cancelled.", 1500);
        release();
      } else {
        release();
        // A 503 is a passing failure: fx says so, and keeps the team and the
        // provider, because the switch to AI Gateway needs its model list.
        await session.waitForPane((pane) => collapsedText(pane).includes(
          "AI Gateway did not answer for Next Team (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team is unchanged. Still using Codex subscription.",
        ), TIMEOUT);
      }
      expect(fxLoginStoreSnapshot(home)).toEqual(beforeAuth);
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("codex");
      await chooseTeam();
      await session.waitForText("Changed Vercel team to Next Team", TIMEOUT);
      expect(savedFxLogin(home).team_id).toBe("team_next");
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("gateway");
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).models.gateway).toBe("openai/gpt-5.6-sol");
      await session.sendText("Use the validated team.");
      await session.waitForReplyAndTurnEnd("TEAM_PREPARATION_OK", TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await session.captureFullScrollbackEscapes();
      await session.sendText("/quit");
      await session.waitForSessionEnd(3000);
      session = null;
    } finally { release(); }
  }, TIMEOUT);
}

tmuxTest("a Vercel team choice names an AI Gateway catalog fx could not connect to", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-team-catalog-refused-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
    teams: [{ id: "team_next", slug: "next-team", name: "Next Team" }],
  });
  chatgptOauth = startFakeChatGptOAuth();
  writeKeyedSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_previous");
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  const settingsPath = join(home, ".fx", "settings.json");
  writeFileSync(settingsPath, JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol" } }));
  const beforeAuth = fxLoginStoreSnapshot(home);
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
    ...chatgptOauth.env,
    FX_TEST_GATEWAY_MODELS_URL: await refusedLoopbackUrl("/coding-agent/v1/models"),
    FX_MODEL: undefined,
    FX_SOUND: "0",
  });
  await session.waitForComposer(TIMEOUT);
  await openProviderPicker(session);
  await session.sendLiteral("vercel");
  await session.sendKeys("Enter");
  await session.waitForText("oauth", TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("next-team", TIMEOUT);
  // No answer at the list check is a passing failure, so the row says busy.
  await session.waitForPane((pane) => /next-team.*AI Gateway busy/.test(pane), TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("could not reach AI Gateway", TIMEOUT);
  const transcript = collapsedText(await session.captureFullScrollback());
  expect(transcript).toContain(
    "fx could not reach AI Gateway to check Next Team, so it did not switch to AI Gateway. Check your network connection or firewall. The current team is unchanged. Still using Codex subscription.",
  );
  expect(transcript).not.toContain("Changed Vercel team");
  expect(fxLoginStoreSnapshot(home)).toEqual(beforeAuth);
  expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("codex");
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, TIMEOUT);

tmuxTest("provider preparation cancellation stops logout fallback", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-logout-preparation-cancel-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  let entered = false;
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  gateway = startFakeGateway([], { models: async () => {
    entered = true;
    await held;
    return new Response("unavailable", { status: 503 });
  } });
  chatgptOauth = startFakeChatGptOAuth();
  const grok = startFakeGrokOAuth();
  try {
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeSeededGrokLogin(home, grok.initialAccessToken);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol" } }));
    session = await startFx(home, stderrPath, gateway, undefined, undefined, { ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined, FX_SOUND: "0" });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForPane(() => entered, 5000);
    await session.sendKeys("C-c");
    await session.waitForText("Provider preparation cancelled.", 1500);
    release();
    await Bun.sleep(100);
    expect(grok.requests.filter((request) => request.path === "/v1/models")).toHaveLength(0);
    expect(existsSync(join(home, ".fx", "chatgpt-auth.json"))).toBe(false);
    expect(existsSync(join(home, ".fx", "grok-auth.json"))).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    await session.waitForSessionEnd(3000);
    session = null;
  } finally { release(); grok.stop(); }
}, TIMEOUT);

tmuxTest("a cancelled provider switch ends at once while its sign-in refresh finishes and saves the login", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-preparation-cancel-refresh-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  let refreshHeld = false;
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  // The issuer holds the refresh, as a slow one does: a cancel must not wait
  // for it, and must not cut it off.
  const issuer = startFakeIssuer({ refresh: async () => {
    refreshHeld = true;
    await held;
    return "renewed-login-token";
  } });
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  try {
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    // Expired, so preparing AI Gateway refreshes it first.
    writeFxLogin(home, issuer.issuerUrl, "expired-login-token", { expiresAtMs: Date.now() - 60_000 });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol" } }));
    session = await startFx(home, stderrPath, gateway, issuer.issuerUrl, undefined, { ...chatgptOauth.env, AI_GATEWAY_API_KEY: undefined, FX_MODEL: undefined, FX_SOUND: "0" });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForPane(() => refreshHeld, 5000);
    await session.sendKeys("C-c");
    await session.waitForText("Provider preparation cancelled.", 1500);
    expect(storedFxLoginToken(home)).toBe("expired-login-token");
    // A logout would wait for the login's lock, which the refresh holds: it
    // is refused at once, and the terminal stays responsive.
    await session.sendText("/logout vercel");
    await session.waitForText("A sign-in refresh is still finishing. Try again in a moment.", 1500);

    release();
    const deadline = Date.now() + 5000;
    while (storedFxLoginToken(home) !== "renewed-login-token" && Date.now() < deadline) await Bun.sleep(25);
    expect(storedFxLoginToken(home)).toBe("renewed-login-token");
    expect(issuer.refreshes).toHaveLength(1);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.sendText("/quit");
    await session.waitForSessionEnd(3000);
    session = null;
  } finally { release(); issuer.stop(); }
}, TIMEOUT);

tmuxTest("provider recovery continues after a held prompt and failed catalog", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-provider-fallback-prompt-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  let entered = false;
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  gateway = startFakeGateway([], { models: async () => {
    entered = true;
    await held;
    return new Response("unavailable", { status: 503 });
  } });
  chatgptOauth = startFakeChatGptOAuth();
  const grok = startFakeGrokOAuth();
  try {
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeSeededGrokLogin(home, grok.initialAccessToken);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol" } }));
    const trace = join(home, "trace.log");
    session = await startFx(home, stderrPath, gateway, undefined, trace, { ...chatgptOauth.env, ...grok.env, FX_MODEL: undefined, FX_SOUND: "0", FX_TRACE_SCOPES: "auth,provider,input,prompt" });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/logout");
    await session.waitForPane(() => entered, 5000);
    await session.sendText("Use the remaining subscription after recovery.");
    await waitForTrace(trace, "pending_prompt_adopted", 3000);
    release();
    await session.waitForText("GROK_DIRECT_RESPONSE", 5000);
    expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe("grok");
    expect(grok.requests.filter((request) => request.path === "/v1/responses")).toHaveLength(1);
    expect(gateway.requests).toHaveLength(0);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally { release(); grok.stop(); }
}, TIMEOUT);


tmuxTest("provider preparation resumes a held prompt after explicit provider retry", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-preparation-explicit-retry-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  let entered = 0;
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth({ modelsResponse: async () => {
    entered++;
    if (entered === 1) {
      await held;
      return new Response("unavailable", { status: 503 });
    }
  } });
  try {
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    const trace = join(home, "trace.log");
    const traceDir = join(home, "tmp");
    mkdirSync(traceDir, { recursive: true });
    session = await startFx(home, stderrPath, gateway, undefined, trace, {
      ...chatgptOauth.env,
      FX_MODEL: undefined,
      FX_SOUND: "0",
      FX_TRACE_SCOPES: "auth,provider,input,prompt",
      TMPDIR: traceDir,
    });
    await session.waitForComposer(TIMEOUT);
    await openProviderPicker(session);
    await session.sendLiteral("codex");
    await session.sendKeys("Enter");
    await session.waitForPane(() => entered === 1, 5000);
    await session.sendText("Retain this prompt across the explicit provider retry.");
    await waitForTrace(trace, "pending_prompt_adopted", 3000);
    release();
    await session.waitForPane((pane) => collapsedText(pane).includes(
      "Codex subscription did not answer (HTTP 503), so fx could not load its model list. Try again in a moment. Still using Vercel AI Gateway.",
    ), TIMEOUT);
    await openProviderPicker(session);
    await session.sendLiteral("codex");
    await session.sendKeys("Enter");
    await session.waitForText("CHATGPT_DIRECT_RESPONSE", 5000);
    const requests = chatgptOauth.requests.filter((request) => request.path === "/chatgpt/responses");
    expect(requests).toHaveLength(1);
    expect(requests[0]!.body).toContain("Retain this prompt across the explicit provider retry.");
    expect(gateway.requests).toHaveLength(0);

    // /trace says the failed preparation held the prompt for a sign-in, and
    // that the same turn went on after the retry.
    await session.waitForComposer(TIMEOUT);
    const before = new Set(traceReportNames(traceDir));
    await session.sendText("/trace");
    const report = await waitForNewTraceReport(traceDir, before);
    const prompts = report.all("sign_in_event").filter((record) => record.event === "prompt");
    const held = prompts.filter((record) => String(record.detail).startsWith("outcome=waits_for_sign_in screen=main turn_id="));
    expect(held).toHaveLength(1);
    expect(held[0]!.failed).toBe(true);
    const turn = String(held[0]!.detail).match(/turn_id=(\d+)/)![1];
    const resumed = prompts.find((record) => String(record.detail).startsWith(`outcome=resumed screen=main turn_id=${turn} `));
    expect(resumed).toBeDefined();
    expect(Number(resumed!.sequence)).toBeGreaterThan(Number(held[0]!.sequence));
    expect(report.all("failed_sign_in_event").some((record) => record.detail === held[0]!.detail)).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally { release(); }
}, TIMEOUT);

tmuxTest("a provider switch names a target catalog fx could not connect to", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-provider-switch-refused-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  const settingsPath = join(home, ".fx", "settings.json");
  session = await startFx(home, stderrPath, gateway, undefined, undefined, {
    ...chatgptOauth.env,
    FX_TEST_OPENAI_CODEX_MODELS_URL: await refusedLoopbackUrl("/chatgpt/models"),
    FX_MODEL: undefined,
    FX_SOUND: "0",
  });
  await session.waitForComposer(TIMEOUT);
  await openProviderPicker(session);
  await session.sendLiteral("codex");
  await session.sendKeys("Enter");
  await session.waitForText("couldn't connect to the model provider", TIMEOUT);
  const transcript = collapsedText(await session.captureFullScrollback());
  expect(transcript).toContain(
    "fx couldn't connect to the model provider to load the target provider catalog. Check your network connection or firewall. Still using Vercel AI Gateway.",
  );
  expect(transcript).not.toContain("could not be validated");
  if (existsSync(settingsPath)) expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).not.toBe("codex");
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, TIMEOUT);

tmuxTest("a provider switch while the model list loads ends the load without waiting for it", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-provider-switch-held-catalog-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  // AI Gateway's model list answers only once the test releases it, as a
  // stalled endpoint does.
  let releaseCatalog!: () => void;
  const catalogReleased = new Promise<void>((resolve) => (releaseCatalog = resolve));
  let noteCatalogAsked!: () => void;
  const catalogAsked = new Promise<void>((resolve) => (noteCatalogAsked = resolve));
  gateway = startFakeGateway([], {
    models: () => {
      noteCatalogAsked();
      return catalogReleased.then(() => [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }]);
    },
  });
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  try {
    session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
      ...chatgptOauth.env,
      FX_MODEL: undefined,
      FX_SOUND: "0",
      FX_TRACE_SCOPES: "auth,catalog",
    });
    await session.waitForComposer(TIMEOUT);
    await waitForTrace(tracePath, "model catalog load begin");
    await catalogAsked;

    // The switch cancels the running load on the input loop
    // (`resetForProviderChange`); the strict input loop guard ends fx on a
    // wait there.
    await openProviderPicker(session);
    await session.sendLiteral("codex");
    await session.sendKeys("Enter");
    await session.waitForText("Switched to Codex subscription", 15_000);

    // The old load ends once its reply comes, and nothing it read lands.
    releaseCatalog();
    await waitForTrace(tracePath, "model catalog dropped late fetch");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    releaseCatalog();
  }
}, TIMEOUT);

tmuxTest("provider preparation completes existing-key recovery for a held prompt", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-preparation-key-recovery-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([fakeGatewayFinalText("KEY_RECOVERY_OK")]);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  linkSync(join(home, ".fx", "chatgpt-auth.json"), join(home, "auth-alias"));
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol" } }));
  const trace = join(home, "trace.log");
  session = await startFx(home, stderrPath, gateway, undefined, trace, { ...chatgptOauth.env, FX_MODEL: undefined, FX_SOUND: "0", FX_TRACE_SCOPES: "auth,provider,input,prompt" });
  await session.waitForComposer(TIMEOUT);
  await session.sendText("Use the Gateway after repair.");
  await waitForTrace(trace, "pending_prompt_awaiting_auth", 5000);
  await openProviderPicker(session);
  await session.sendLiteral("vercel");
  await session.sendKeys("Enter");
  await session.waitForText("api-key", TIMEOUT);
  await session.sendLiteral("api-key");
  await session.sendKeys("Enter");
  await session.waitForText("env", TIMEOUT);
  await session.sendLiteral("env");
  await session.sendKeys("Enter");
  await session.waitForText("KEY_RECOVERY_OK", 5000);
  expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe("gateway");
  expect(gateway.requests).toHaveLength(1);
  expect(JSON.stringify(gateway.requests[0]!.body)).toContain("Use the Gateway after repair.");
  expect(gateway.requests[0]!.headers.get("authorization")).toBe(`Bearer ${ENV_TOKEN}`);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}, TIMEOUT);

tmuxTest("a switch to AI Gateway with an API key that the model list refuses names the API key, not /login", async () => {
  for (const [status, want] of [
    [401, "Vercel AI Gateway did not accept the API key for its model list (HTTP 401). Check the API key, then switch again. Still using Codex subscription."],
    [403, "Vercel AI Gateway refused access to its model list (HTTP 403). Check that this account or team can use Vercel AI Gateway, then switch again. Still using Codex subscription."],
  ] as const) {
    home = mkdtempSync(join(tmpdir(), `fx-switch-key-refused-${status}-`));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], { models: () => new Response("refused", { status }) });
    chatgptOauth = startFakeChatGptOAuth();
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    const settingsPath = join(home, ".fx", "settings.json");
    writeFileSync(settingsPath, JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol" } }));
    const trace = join(home, "trace.log");
    session = await startFx(home, stderrPath, gateway, undefined, trace, { ...chatgptOauth.env, FX_MODEL: undefined, FX_SOUND: "0", FX_TRACE_SCOPES: "provider" });
    await session.waitForComposer(TIMEOUT);
    await openProviderPicker(session);
    await session.sendLiteral("vercel");
    await session.sendKeys("Enter");
    await session.waitForText("api-key", TIMEOUT);
    await session.sendLiteral("api-key");
    await session.sendKeys("Enter");
    await session.waitForText("env", TIMEOUT);
    await session.sendLiteral("env");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => collapsedText(pane).includes(want), TIMEOUT);
    // The trace keeps the HTTP status, so a bug report shows why.
    await waitForTrace(trace, `category=authentication http_status=${status}`, 5000);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("Sign in again with /login");
    expect(scrollback).not.toContain(ENV_TOKEN);
    expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("codex");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await session.kill();
    session = null;
    gateway.stop();
    gateway = null;
    chatgptOauth.stop();
    chatgptOauth = null;
  }
}, 2 * TIMEOUT);

// Another fx process refreshed the shared login after this one loaded the
// model list, and the gateway stopped accepting the old token. The model list
// reads the stored login before it fetches instead of falling back to the
// public list (tests/tla/session_title/SessionTitle.tla
// CatalogFirstSendUsesStore).
tmuxTest(
  "model list uses the login another fx refreshed after launch",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-auth-rotated-catalog-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const tracePath = join(home, "trace.log");
    const ROTATED_TOKEN = "rotated-login-token";
    let accepted = LOGIN_TOKEN;
    const publicModel = { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] };
    gateway = startFakeGateway([], {
      models: (request) => {
        const authorization = request.headers.get("authorization");
        if (authorization === null) return [publicModel];
        if (authorization !== `Bearer ${accepted}`) {
          return Response.json({ error: { message: "Invalid token" } }, { status: 401 });
        }
        return accepted === ROTATED_TOKEN
          ? [publicModel, { id: "private/red-kite", type: "language", tags: ["tool-use"] }]
          : [publicModel, { id: "private/blue-hornbill", type: "language", tags: ["tool-use"] }];
      },
    });
    oauth = startFakeOAuth("unexpected-refresh-token");
    writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, "team_123", "acct_fixture");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_TRACE_SCOPES: "auth,catalog",
    });
    await session.waitForComposer(TIMEOUT);
    await waitForModelRequestCount(gateway, 1);
    expect(gateway.modelRequests[0].headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);

    rotateFxLogin(home, ROTATED_TOKEN);
    accepted = ROTATED_TOKEN;
    // The picker reloads the list only 5 s after the last load
    // (picker_revalidate_floor_ms in src/core/app/model_cache_runtime.zig).
    await Bun.sleep(5_500);
    await session.sendText("/model");
    await session.waitForPane((pane) => pane.includes("private/red-kite"), TIMEOUT);

    const authorizations = gateway.modelRequests.map((request) => request.headers.get("authorization"));
    expect(authorizations.slice(1)).toEqual([`Bearer ${ROTATED_TOKEN}`]);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(0);
    const loads = readFileSync(tracePath, "utf8").split("\n").filter((line) =>
      line.includes("[catalog] event=model_catalog_load ")
    );
    expect(loads.at(-1)).toContain("effective_access=authenticated");
    expect(loads.at(-1)).toContain("anonymous_fallback=false");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "picking a Vercel team with Token Pass confirms active credit instead of asking to buy it",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-token-pass-active-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models: (request) => {
        const teamId = new URL(request.url).searchParams.get("teamId");
        return tokenPassCatalog(teamId === "team_tp");
      },
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        if (url.searchParams.get("teamId") === "team_tp") {
          return Response.json({
            balance: "12.50",
            token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
          });
        }
        return Response.json({ balance: "12.50", token_pass: null });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_plain", slug: "plain-team", name: "Plain Team" },
        { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("tp-team", TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Token Pass Team (tp-team).", TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("Vercel Token Pass is active ($79.93 remaining).");
    expect(scrollback).not.toContain("Get Vercel Token Pass");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const TOKEN_PASS_DEFAULT = "deepseek/deepseek-v4.1-flash";
const TOKEN_PASS_ACTIVE_NOTICE = `Token Pass is active, so fx uses ${TOKEN_PASS_DEFAULT}. Change it with /model.`;
const GATEWAY_DEFAULT = "google/gemini-4-neon";

/// A fake AI Gateway for a change into or out of Token Pass: the catalog
/// lists fx's built-in default and the Token Pass models, marked for a team
/// with a pass (`hasPass`), the credits reply says the same, and every model
/// request gets a numbered reply.
function tokenPassSwitchGateway(hasPass: (request: Request) => boolean) {
  let replies = 0;
  return startDynamicFakeGateway(() => fakeGatewayFinalText(`SWITCH_REPLY_${++replies}`), {
    models: (request) => [{ id: GATEWAY_DEFAULT, type: "language", tags: ["tool-use"] }, ...tokenPassCatalog(hasPass(request))],
    usage: (url, request) => {
      if (url.pathname !== "/coding-agent/v1/credits") return null;
      return Response.json(hasPass(request)
        ? { balance: "0", token_pass: { remaining: "4.84", resets_at: "2027-01-16T08:00:00.000Z" } }
        : { balance: "12.50", token_pass: null });
    },
  });
}

/// The model of each model request `send` makes.
async function modelsOfRequests(fake: ReturnType<typeof startDynamicFakeGateway>, send: () => Promise<void>): Promise<string[]> {
  const before = fake.requests.length;
  await send();
  return fake.requests.slice(before).map((request) => request.headers.get("ai-language-model-id") ?? "");
}

/// `/provider`, then Vercel AI Gateway with the API key in AI_GATEWAY_API_KEY.
async function switchToGatewayWithEnvKey(target: TmuxSession, switched: string): Promise<void> {
  await openProviderPicker(target);
  await target.sendLiteral("vercel");
  await target.sendKeys("Enter");
  await target.waitForText("api-key", TIMEOUT);
  await target.sendLiteral("api-key");
  await target.sendKeys("Enter");
  await target.waitForText("env", TIMEOUT);
  await target.sendLiteral("env");
  await target.sendKeys("Enter");
  await target.waitForPane((pane) => collapsedText(pane).includes(switched), TIMEOUT);
}

tmuxTest(
  "a switch to AI Gateway on a Token Pass team moves to the Token Pass default unless Token Pass pays for the model or FX_MODEL names one",
  async () => {
    const cases = [
      { name: "no saved AI Gateway model", saved: undefined, env: undefined, want: TOKEN_PASS_DEFAULT, notice: true },
      { name: "a saved model Token Pass does not pay for", saved: FAKE_GATEWAY_MODEL, env: undefined, want: TOKEN_PASS_DEFAULT, notice: true },
      { name: "a saved model Token Pass pays for", saved: "zai/glm-5.3", env: undefined, want: "zai/glm-5.3", notice: false },
      { name: "FX_MODEL", saved: undefined, env: FAKE_GATEWAY_MODEL, want: FAKE_GATEWAY_MODEL, notice: false },
    ];
    for (const item of cases) {
      home = mkdtempSync(join(tmpdir(), "fx-switch-token-pass-"));
      stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const fake = tokenPassSwitchGateway(() => true);
      gateway = fake;
      chatgptOauth = startFakeChatGptOAuth();
      writeSeededChatGptLogin(home, chatgptOauth.accessToken);
      const settingsPath = join(home, ".fx", "settings.json");
      writeFileSync(settingsPath, JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol", ...(item.saved ? { gateway: item.saved } : {}) } }));
      session = await startFx(home, stderrPath, fake, undefined, undefined, { ...chatgptOauth.env, FX_MODEL: item.env });
      await session.waitForComposer(TIMEOUT);

      await switchToGatewayWithEnvKey(session, `Switched to Vercel AI Gateway with ${item.want}.`);
      const used = await modelsOfRequests(fake, async () => {
        await session!.sendText("First message on AI Gateway.");
        await session!.waitForReplyAndTurnEnd("SWITCH_REPLY_1", TIMEOUT);
      });
      expect(used, item.name).toEqual([item.want]);
      const scrollback = collapsedText(await session.captureFullScrollback());
      expect(scrollback.includes(TOKEN_PASS_ACTIVE_NOTICE), item.name).toBe(item.notice);
      expect(JSON.parse(readFileSync(settingsPath, "utf8")).models.gateway, item.name).toBe(item.want);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session.kill();
      session = null;
      fake.stop();
      gateway = null;
      chatgptOauth.stop();
      chatgptOauth = null;
      rmSync(home, { recursive: true, force: true });
      home = null;
    }
  },
  4 * TIMEOUT,
);

tmuxTest(
  "a switch to AI Gateway on a team without Token Pass keeps the model it chose before and says nothing about Token Pass",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-switch-no-token-pass-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fake = tokenPassSwitchGateway(() => false);
    gateway = fake;
    chatgptOauth = startFakeChatGptOAuth();
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol", gateway: FAKE_GATEWAY_MODEL } }));
    session = await startFx(home, stderrPath, fake, undefined, undefined, { ...chatgptOauth.env, FX_MODEL: undefined });
    await session.waitForComposer(TIMEOUT);

    await switchToGatewayWithEnvKey(session, `Switched to Vercel AI Gateway with ${FAKE_GATEWAY_MODEL}.`);
    const used = await modelsOfRequests(fake, async () => {
      await session!.sendText("First message on AI Gateway.");
      await session!.waitForReplyAndTurnEnd("SWITCH_REPLY_1", TIMEOUT);
    });
    expect(used).toEqual([FAKE_GATEWAY_MODEL]);
    expect(await session.captureFullScrollback()).not.toContain("Token Pass is");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

/// `/login`, Vercel, oauth, then the team whose slug is `slug`, from the two
/// teams `tokenPassTeams` lists. Waits until fx says it changed the team.
async function pickTokenPassTestTeam(target: TmuxSession, slug: "plain-team" | "tp-team"): Promise<void> {
  const changed = "Changed Vercel team to";
  const seen = await scrollbackCount(target, changed);
  await target.sendText("/login");
  await target.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
  await target.sendKeys("Enter");
  await target.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
  await target.sendKeys("Enter");
  // The list has loaded once a row names the current team, and the
  // highlight starts on that row: the other team is one row down or up.
  const current = await target.waitForPane((pane) => /^\s*(plain-team|tp-team) · current\s*$/m.test(pane), TIMEOUT);
  if (!new RegExp(`^\\s*${slug} · current\\s*$`, "m").test(current)) await target.sendKeys(slug === "tp-team" ? "Down" : "Up");
  await target.sendKeys("Enter");
  await waitForNewScrollbackText(target, changed, seen);
}

const tokenPassTeams = [
  { id: "team_plain", slug: "plain-team", name: "Plain Team" },
  { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
];

tmuxTest(
  "changing the Vercel team into Token Pass moves the session to the Token Pass default, and out of it moves back",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-team-token-pass-model-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fake = tokenPassSwitchGateway((request) => new URL(request.url).searchParams.get("teamId") === "team_tp");
    gateway = fake;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: tokenPassTeams });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");
    session = await startFx(home, stderrPath, fake, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    const send = (text: string, reply: string) => modelsOfRequests(fake, async () => {
      await session!.sendText(text);
      await session!.waitForReplyAndTurnEnd(reply, TIMEOUT);
    });
    expect(await send("On the plain team.", "SWITCH_REPLY_1")).toEqual([GATEWAY_DEFAULT]);

    const active = await scrollbackCount(session, TOKEN_PASS_ACTIVE_NOTICE);
    await pickTokenPassTestTeam(session, "tp-team");
    await waitForNewScrollbackText(session, TOKEN_PASS_ACTIVE_NOTICE, active);
    expect(await send("On the Token Pass team.", "SWITCH_REPLY_2")).toEqual([TOKEN_PASS_DEFAULT]);

    const inactive = `Token Pass is not active, so fx uses ${GATEWAY_DEFAULT}. Change it with /model.`;
    await pickTokenPassTestTeam(session, "plain-team");
    await waitForNewScrollbackText(session, inactive, 0);
    expect(await send("Back on the plain team.", "SWITCH_REPLY_3")).toEqual([GATEWAY_DEFAULT]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "changing the Vercel team into a used-up Token Pass says so once, and not again after replies AI Gateway credit paid for",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-team-token-pass-used-up-replies-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const onPassTeam = (request: Request) => new URL(request.url).searchParams.get("teamId") === "team_tp";
    let replies = 0;
    const fake = startDynamicFakeGateway(() => {
      replies += 1;
      // AI Gateway credit pays for every reply on the Token Pass team.
      return replies === 1
        ? fakeGatewayFinalText("PLAIN_TEAM_REPLY")
        : fakeGatewayRoutedFinalText(`USED_UP_TEAM_REPLY_${replies}`, tokenPassUsedUpRouting);
    }, {
      models: (request) => [{ id: GATEWAY_DEFAULT, type: "language", tags: ["tool-use"] }, ...tokenPassCatalog(onPassTeam(request))],
      usage: (url, request) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json(onPassTeam(request)
          ? { balance: "4.00", token_pass: { granted: "18.87", remaining: "0", resets_at: "2027-01-14T08:00:00.000Z", window: null } }
          : { balance: "12.50", token_pass: null });
      },
    });
    gateway = fake;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: tokenPassTeams });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");
    session = await startFx(home, stderrPath, fake, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    const send = (text: string, reply: string) => modelsOfRequests(fake, async () => {
      await session!.sendText(text);
      await session!.waitForReplyAndTurnEnd(reply, TIMEOUT);
    });
    expect(await send("On the plain team.", "PLAIN_TEAM_REPLY")).toEqual([GATEWAY_DEFAULT]);

    const usedUp = `Token Pass credit is used up until 2027-01-14, so AI Gateway credit pays for ${TOKEN_PASS_DEFAULT}. Change it with /model.`;
    await pickTokenPassTestTeam(session, "tp-team");
    // The line wraps inside the model's name at this width, so the test reads
    // the screen with all whitespace taken out.
    const unspaced = (text: string) => text.replace(/\s+/g, "");
    await session.waitForPane((pane) => unspaced(pane).includes(unspaced(usedUp)), TIMEOUT);
    expect(await send("On the Token Pass team.", "USED_UP_TEAM_REPLY_2")).toEqual([TOKEN_PASS_DEFAULT]);
    expect(await send("Still on it.", "USED_UP_TEAM_REPLY_3")).toEqual([TOKEN_PASS_DEFAULT]);

    // The team change already said AI Gateway credit pays, so the line after
    // a reply on credit stays out of this session.
    const scrollback = unspaced(await session.captureFullScrollback());
    expect(scrollback.split(unspaced(usedUp)).length - 1).toBe(1);
    expect(scrollback).not.toContain(unspaced("Token Pass is used up for now"));
    expect(scrollback).not.toContain(unspaced("Token Pass is active"));
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "a model the user picks on a Token Pass team stays when the team changes",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-team-token-pass-picked-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const fake = tokenPassSwitchGateway((request) => new URL(request.url).searchParams.get("teamId") === "team_tp");
    gateway = fake;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, { teams: tokenPassTeams });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");
    session = await startFx(home, stderrPath, fake, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    const active = await scrollbackCount(session, TOKEN_PASS_ACTIVE_NOTICE);
    await pickTokenPassTestTeam(session, "tp-team");
    await waitForNewScrollbackText(session, TOKEN_PASS_ACTIVE_NOTICE, active);

    await session.sendText("/model moonshotai/kimi-k3");
    await session.waitForText("moonshotai/kimi-k3", TIMEOUT);
    await session.waitForPane((pane) => collapsedText(pane).includes("Switched to moonshotai/kimi-k3"), TIMEOUT);
    await pickTokenPassTestTeam(session, "plain-team");
    const used = await modelsOfRequests(fake, async () => {
      await session!.sendText("Still on my model.");
      await session!.waitForReplyAndTurnEnd("SWITCH_REPLY_1", TIMEOUT);
    });
    expect(used).toEqual(["moonshotai/kimi-k3"]);
    expect(await session.captureFullScrollback()).not.toContain("Token Pass is not active");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  90_000,
);

tmuxTest(
  "picking a Vercel team whose Token Pass credit is used up says until when instead of active with $0.00",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-token-pass-used-up-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models: (request) => {
        const teamId = new URL(request.url).searchParams.get("teamId");
        return tokenPassCatalog(teamId === "team_tp");
      },
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        if (url.searchParams.get("teamId") === "team_tp") {
          return Response.json({
            balance: "0",
            token_pass: { granted: "18.87", remaining: "0", resets_at: "2027-01-14T08:00:00.000Z", window: null },
          });
        }
        return Response.json({ balance: "12.50", token_pass: null });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_plain", slug: "plain-team", name: "Plain Team" },
        { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("tp-team", TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Token Pass Team (tp-team).", TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("Vercel Token Pass credit is used up until 2027-01-14.");
    expect(scrollback).not.toContain("Token Pass is active");
    expect(scrollback).not.toContain("Get $150 of tokens");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "picking a Vercel team while a gateway endpoint is set sends the login to no Gateway address",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-gateway-endpoint-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const bearers: string[] = [];
    const seen = (request: Request) => bearers.push(request.headers.get("authorization") ?? "none");
    gateway = startFakeGateway([], {
      models: (request) => {
        seen(request);
        return tokenPassCatalog(false);
      },
      usage: (_url, request) => {
        seen(request);
        return Response.json({ balance: "12.50", token_pass: null });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_plain", slug: "plain-team", name: "Plain Team" },
        { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");
    const endpointKey = "vck_gateway_endpoint_tui";
    writeFileSync(join(home, ".fx", "endpoint.key"), `${endpointKey}\n`, { mode: 0o600 });
    chmodSync(join(home, ".fx", "endpoint.key"), 0o600);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ gateway_endpoint: { base_url: gateway.baseUrl, key_file: "endpoint.key" } }) + "\n",
      { mode: 0o600 },
    );

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForText("A gateway endpoint in ~/.fx/settings.json is in use;", TIMEOUT);
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("tp-team", TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    // The team is kept for when the setting is removed, and the endpoint stays in use.
    await session.waitForPane((pane) => pane.split("A gateway endpoint in ~/.fx/settings.json is in use;").length > 2, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(await session.captureFullScrollback()).not.toContain("could not be loaded");

    // Only the endpoint's key reached the Gateway address; the login never did.
    expect(bearers.length).toBeGreaterThan(0);
    expect(bearers.filter((bearer) => bearer !== `Bearer ${endpointKey}`)).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const ENDPOINT_IN_USE = "A gateway endpoint in ~/.fx/settings.json is in use;";
const ENDPOINT_KEY = "vck_gateway_endpoint_tui";

/** A fake gateway that stands in for the endpoint, and every bearer it saw. */
function startEndpointGateway(): { fake: ReturnType<typeof startFakeGateway>; bearers: string[] } {
  const bearers: string[] = [];
  const seen = (request: Request) => bearers.push(request.headers.get("authorization") ?? "none");
  const fake = startFakeGateway([], {
    models: (request) => {
      seen(request);
      return tokenPassCatalog(false);
    },
    usage: (_url, request) => {
      seen(request);
      return Response.json({ balance: "12.50", token_pass: null });
    },
  });
  return { fake, bearers };
}

function writeEndpointSettings(testHome: string, baseUrl: string, extra: Record<string, unknown> = {}): void {
  mkdirSync(join(testHome, ".fx"), { recursive: true, mode: 0o700 });
  writeFileSync(join(testHome, ".fx", "endpoint.key"), `${ENDPOINT_KEY}\n`, { mode: 0o600 });
  chmodSync(join(testHome, ".fx", "endpoint.key"), 0o600);
  writeFileSync(
    join(testHome, ".fx", "settings.json"),
    JSON.stringify({ ...extra, gateway_endpoint: { base_url: baseUrl, key_file: "endpoint.key" } }) + "\n",
    { mode: 0o600 },
  );
}

profileStoredKeyTmuxTest(
  "the status panel identifies the Gateway bearer token file without showing its contents",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-endpoint-bearer-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const endpoint = startEndpointGateway();
    gateway = endpoint.fake;
    writeEndpointSettings(home, gateway.baseUrl);
    const gateway_endpoint = { base_url: gateway.baseUrl, auth: { type: "bearer", file: "endpoint.key" } };
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ gateway_endpoint }));
    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      AI_GATEWAY_API_KEY: undefined, FX_GATEWAY_BASE_URL: undefined, FX_GATEWAY_CHAT_URL: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    const panel = await readStatusPanel(session, TIMEOUT, (text) => panelAuth(text) === "gateway endpoint");
    expect(panelAuth(panel)).toBe("gateway endpoint");
    expect(await session.captureFullScrollback()).not.toContain(ENDPOINT_KEY);
    expect(readFileSync(stderrPath, "utf8")).not.toContain(ENDPOINT_KEY);
    expect(endpoint.bearers).toContain(`Bearer ${ENDPOINT_KEY}`);
  }, 60_000,
);

profileStoredKeyTmuxTest(
  "an API key pasted while a gateway endpoint is set is saved and kept for when the setting is removed",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-endpoint-key-paste-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const endpoint = startEndpointGateway();
    gateway = endpoint.fake;
    writeEndpointSettings(home, gateway.baseUrl);

    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_DISABLE_KEYCHAIN: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/provider vercel api-key new");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText("vck_pasted_key_for_later");
    await session.sendKeys("Enter");
    await session.waitForText("Saved the API key to profile file.", TIMEOUT);
    await session.waitForText(ENDPOINT_IN_USE, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(await session.captureFullScrollback()).not.toContain("could not make it active");
    expect(savedCredentialSource(home)).toBe("stored_key");
    expect(readFileSync(join(home, ".fx", "api-key"), "utf8")).toContain("vck_pasted_key_for_later");

    // The endpoint's key stays in use.
    const panel = await readStatusPanel(session, TIMEOUT, (text) => panelAuth(text) === "gateway endpoint");
    expect(panelAuth(panel)).toBe("gateway endpoint");
    expect(endpoint.bearers.filter((bearer) => bearer !== `Bearer ${ENDPOINT_KEY}`)).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

profileStoredKeyTmuxTest(
  "an API key pasted while the gateway endpoint's key file cannot be used is still saved for when the setting is removed",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-endpoint-key-paste-unusable-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const endpoint = startEndpointGateway();
    gateway = endpoint.fake;
    writeEndpointSettings(home, gateway.baseUrl);
    // Other users can read the key file, so fx refuses it.
    chmodSync(join(home, ".fx", "endpoint.key"), 0o644);

    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_DISABLE_KEYCHAIN: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    // With no key to list, the api-key method opens the key field at once.
    await session.sendText("/provider vercel api-key");
    await session.waitForText("Paste or type a key", TIMEOUT);
    await session.sendLiteralText("vck_pasted_key_for_later");
    await session.sendKeys("Enter");
    await session.waitForText("Saved the API key to profile file.", TIMEOUT);
    await session.waitForText(ENDPOINT_IN_USE, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(await session.captureFullScrollback()).not.toContain("could not make it active");
    expect(savedCredentialSource(home)).toBe("stored_key");
    expect(readFileSync(join(home, ".fx", "api-key"), "utf8")).toContain("vck_pasted_key_for_later");
    // With no usable key, fx may ask for the public model list; no credential goes with it.
    expect(endpoint.bearers.filter((bearer) => bearer !== "none")).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

profileStoredKeyTmuxTest(
  "a saved key chosen while a gateway endpoint is set is kept for when the setting is removed",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-endpoint-saved-key-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const endpoint = startEndpointGateway();
    gateway = endpoint.fake;
    writeEndpointSettings(home, gateway.baseUrl);
    writeFileSync(join(home, ".fx", "api-key"), "vck_saved_key_for_later\n", { mode: 0o600 });
    chmodSync(join(home, ".fx", "api-key"), 0o600);

    session = await startFx(home, stderrPath, gateway, undefined, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_DISABLE_KEYCHAIN: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/provider vercel api-key");
    await session.waitForPane((pane) => pane.includes("saved by fx") && pane.includes("paste a key"), TIMEOUT);
    // The rows are env, saved, and new.
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText(ENDPOINT_IN_USE, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(savedCredentialSource(home)).toBe("stored_key");

    const panel = await readStatusPanel(session, TIMEOUT, (text) => panelAuth(text) === "gateway endpoint");
    expect(panelAuth(panel)).toBe("gateway endpoint");
    expect(endpoint.bearers.filter((bearer) => bearer !== `Bearer ${ENDPOINT_KEY}`)).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "picking a Vercel team on another provider while a gateway endpoint is set keeps the team for when the setting is removed",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-endpoint-team-codex-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const endpoint = startEndpointGateway();
    gateway = endpoint.fake;
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_plain", slug: "plain-team", name: "Plain Team" },
        { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");
    writeEndpointSettings(home, gateway.baseUrl, { provider: "codex", models: { codex: "gpt-5.6-sol" } });

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_MODEL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login vercel oauth");
    const teamList = await session.waitForText("tp-team", TIMEOUT);
    // No team was checked with the login, so none reads as busy.
    expect(teamList).not.toContain("AI Gateway busy");
    const seen = await scrollbackCount(session, ENDPOINT_IN_USE);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await waitForNewScrollbackText(session, ENDPOINT_IN_USE, seen);
    await session.waitForComposer(TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("could not reach AI Gateway");
    expect(scrollback).not.toContain("could not be loaded");
    // The pick is the last chosen login in the login store, which a fresh
    // fx starts on once the setting is removed. Its entry names the old
    // record, which stays where an old fx reads it.
    const auth = storedKeyedFxLogin(home);
    expect(auth?.team_id).toBe("team_tp");
    expect(existsSync(join(home, ".fx", "auth.json"))).toBe(true);
    expect(savedCredentialSource(home)).toBe("fx_login");
    // The provider is unchanged: the team applies once the setting is removed.
    expect(JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")).provider).toBe("codex");
    expect(endpoint.bearers.filter((bearer) => bearer !== `Bearer ${ENDPOINT_KEY}`)).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "picking a Vercel team with catalog Token Pass marks confirms active when credits fails",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-token-pass-marks-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models: () => tokenPassCatalog(true),
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({ error: { message: "unavailable" } }, { status: 500 });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_plain", slug: "plain-team", name: "Plain Team" },
        { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("tp-team", TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Token Pass Team (tp-team).", TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("Vercel Token Pass is active.");
    expect(scrollback).not.toContain("Get Vercel Token Pass");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "picking a Vercel team omits the buy offer when credits fails and catalog has no marks",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-token-pass-unknown-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models: () => tokenPassCatalog(false),
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({ error: { message: "unavailable" } }, { status: 500 });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_a", slug: "team-a", name: "Team A" },
        { id: "team_b", slug: "team-b", name: "Team B" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_a");

    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
      AI_GATEWAY_API_KEY: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("team-b", TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText("Changed Vercel team to Team B (team-b).", TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("Get Vercel Token Pass");
    expect(scrollback).not.toContain("Vercel Token Pass is active");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "switching from Codex to a Vercel Token Pass team confirms active credit instead of asking to buy it",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-codex-to-token-pass-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([], {
      models: () => tokenPassCatalog(true),
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return Response.json({
          balance: "12.50",
          token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
        });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [{ id: "team_tp", slug: "tp-team", name: "Token Pass Team" }],
    });
    const chatgptOauth = startFakeChatGptOAuth();
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_tp");
    writeSeededChatGptLogin(home, chatgptOauth.accessToken);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ provider: "codex", models: { codex: "gpt-5.6-sol", gateway: FAKE_GATEWAY_MODEL } }),
    );
    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
        ...chatgptOauth.env,
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_MODELS_URL: undefined,
        FX_MODEL: undefined,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/login");
      await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("tp-team", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("Changed Vercel team to Token Pass Team (tp-team).", TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Vercel Token Pass is active ($79.93 remaining).");
      expect(scrollback).not.toContain("Get Vercel Token Pass");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      chatgptOauth.stop();
    }
  },
  60_000,
);

/// Saves an AI Gateway session, then starts fx with its first instance on
/// Codex, launches a second instance, and resumes the saved session there, so
/// the instance on show runs on AI Gateway. The gateway counts its credits
/// requests and answers that the team has Token Pass; its catalog has no Token
/// Pass marks, so only a credits answer can say so. Returns once the Token
/// Pass check has answered.
async function showGatewayInstanceBesideCodexFirst() {
  home = mkdtempSync(join(tmpdir(), "fx-tui-token-pass-codex-first-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  const workspace = join(home, "workspace");
  mkdirSync(workspace, { recursive: true });
  let credits = 0;
  gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_SEED_REPLY")], {
    usage: (url) => {
      if (url.pathname !== "/coding-agent/v1/credits") return null;
      credits += 1;
      return Response.json({
        balance: "12.50",
        token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
      });
    },
  });
  oauth = startFakeOAuth(null);
  chatgptOauth = startFakeChatGptOAuth();
  writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
  writeSeededChatGptLogin(home, chatgptOauth.accessToken);
  const models = { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" };
  const settingsPath = join(home, ".fx", "settings.json");
  writeFileSync(settingsPath, JSON.stringify({ provider: "gateway", credential_source: "fx_login", models }) + "\n", { mode: 0o600 });
  const seeded = await runFx(["ask", "--json", "Save the AI Gateway session."], {
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_MODEL: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
    },
    timeoutMs: TIMEOUT,
  });
  expect(seeded.code, `stdout: ${seeded.stdout}\nstderr: ${seeded.stderr}`).toBe(0);
  expect(seeded.stdout).toContain("GATEWAY_SEED_REPLY");
  // The first instance runs on Codex, and no Token Pass answer is saved.
  writeFileSync(settingsPath, JSON.stringify({ provider: "codex", credential_source: "fx_login", models }) + "\n", { mode: 0o600 });
  rmSync(join(home, ".fx", "token-pass.json"), { force: true });

  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
    ...chatgptOauth.env,
    AI_GATEWAY_API_KEY: undefined,
    FX_MODEL: undefined,
    FX_TRACE_SCOPES: "token_pass",
  }, workspace);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/launch");
  await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
  await session.waitForComposer(TIMEOUT);
  const creditsBeforeShow = credits;
  await session.sendText("/resume");
  await session.waitForPane((pane) => pane.includes("Sessions") && /\bturns?\b/.test(pane), TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("» session resumed:", TIMEOUT);
  await waitForTrace(tracePath, "check answered");
  return { fx: session, tracePath, creditsBeforeShow, credits: () => credits };
}

// The first instance's provider, Codex, has no credits lookup, so a check
// that asked it would send no credits request and answer none.
tmuxTest(
  "the Token Pass check asks AI Gateway's credits when the first instance runs on Codex",
  async () => {
    const shown = await showGatewayInstanceBesideCodexFirst();

    expect(shown.credits() - shown.creditsBeforeShow).toBeGreaterThanOrEqual(1);
    const trace = readFileSync(shown.tracePath, "utf8");
    expect(trace).not.toContain("check answered answer=none");
    expect(trace).toContain("check answered answer=has_pass");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

// Asking the first instance's provider, Codex, would say credits are
// unavailable on the AI Gateway instance on show.
tmuxTest(
  "/credits on an AI Gateway instance asks AI Gateway when the first instance runs on Codex",
  async () => {
    const shown = await showGatewayInstanceBesideCodexFirst();
    const before = shown.credits();

    await shown.fx.sendText("/credits");
    await shown.fx.waitForPane(
      (pane) => pane.includes("credits: balance=") || pane.includes("Credits are unavailable"),
      TIMEOUT,
    );
    const scrollback = await shown.fx.captureFullScrollback();
    expect(scrollback).not.toContain("Credits are unavailable for the selected provider");
    expect(scrollback).toContain("» credits: balance=12.50");
    expect(shown.credits()).toBe(before + 1);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "picking a Vercel team with a stalled credits endpoint does not hang and confirms active from catalog marks",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-tui-team-token-pass-slow-credits-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    let releaseCredits = () => {};
    gateway = startFakeGateway([], {
      models: () => tokenPassCatalog(true),
      usage: (url) => {
        if (url.pathname !== "/coding-agent/v1/credits") return null;
        return new Promise<Response>((resolve) => {
          releaseCredits = () =>
            resolve(Response.json({
              balance: "12.50",
              token_pass: { remaining: "79.92906", resets_at: "2026-12-05T08:00:00.000Z" },
            }));
        });
      },
    });
    oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
      teams: [
        { id: "team_plain", slug: "plain-team", name: "Plain Team" },
        { id: "team_tp", slug: "tp-team", name: "Token Pass Team" },
      ],
    });
    writeSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_plain");

    try {
      session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, undefined, {
        AI_GATEWAY_API_KEY: undefined,
        FX_TEST_GATEWAY_MODELS_URL: undefined,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/login");
      await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("tp-team", TIMEOUT);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Changed Vercel team to Token Pass Team (tp-team).", TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Vercel Token Pass is active.");
      expect(scrollback).not.toContain("Get Vercel Token Pass");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      releaseCredits();
    }
  },
  60_000,
);

tmuxTest(
  "Google Gemini API key setup in /provider switches provider, keeps 0600 key out of screen, and /logout google removes it",
  async () => {
    const TEST_GEMINI_KEY = "AIza-e2e-gemini-secret-key-1234";
    home = mkdtempSync(join(tmpdir(), "fx-tui-google-api-key-"));
    stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    gateway = startFakeGateway([]);

    session = await startFx(home, stderrPath, gateway);
    await session.waitForComposer(TIMEOUT);

    await session.sendText("/provider");
    const providerList = await session.waitForPane(
      (pane) =>
        pane.includes("vercel") &&
        pane.includes("codex") &&
        pane.includes("grok") &&
        /^\s*google\s*$/m.test(pane),
      TIMEOUT,
    );
    expect(providerList).not.toContain("Gemini API key");

    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    const methodList = await session.waitForPane(
      (pane) =>
        pane.includes("plan    · Sign in with Google (AI Ultra)") &&
        pane.includes("api-key · Gemini API key"),
      TIMEOUT,
    );
    expect(methodList.indexOf("plan    · Sign in with Google (AI Ultra)")).toBeLessThan(
      methodList.indexOf("api-key · Gemini API key"),
    );

    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    const pasteStage = await session.waitForPane(
      (pane) => pane.includes("Paste or type a key") && pane.includes("enter saves"),
      TIMEOUT,
    );
    expect(pasteStage).toContain("enter saves");

    await session.sendLiteralText(TEST_GEMINI_KEY);
    const maskedStage = await session.waitForPane(
      (pane) => pane.includes("•".repeat(Math.min(TEST_GEMINI_KEY.length, 32))),
      TIMEOUT,
    );
    expect(maskedStage).not.toContain(TEST_GEMINI_KEY);

    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) =>
        pane.includes("Gemini API key saved.") &&
        pane.includes("Switched to Google with gemini-helium."),
      TIMEOUT,
    );

    const keyPath = join(home, ".fx", "gemini-api-key");
    expect(existsSync(keyPath)).toBe(true);
    expect(readFileSync(keyPath, "utf8")).toBe(TEST_GEMINI_KEY);
    expect(statSync(keyPath).mode & 0o777).toBe(0o600);

    await session.sendText("/provider");
    const connectedList = await session.waitForPane(
      (pane) => pane.includes("google · Gemini API key · current"),
      TIMEOUT,
    );
    expect(connectedList).toContain("google · Gemini API key · current");
    await session.sendKeys("Escape");
    await session.sendKeys("C-u");
    await session.waitForPane((pane) => !pane.includes("google · Gemini API key"), TIMEOUT);

    await session.sendText("/model");
    const modelPicker = await session.waitForPane(
      (pane) =>
        pane.includes("Gemini 4 Hydrogen") &&
        pane.includes("Gemini 4 Neon") &&
        pane.includes("Gemini 4 Carbon") &&
        pane.includes("Gemini 3.5 Flash-Lite"),
      TIMEOUT,
    );
    expect(modelPicker).toContain("Google catalog: authenticated with Gemini API key.");
    // Helium, the default, leads, then Neon, Carbon, and Hydrogen, whatever order Google lists them in.
    const order = ["Gemini Helium", "Gemini 4 Neon", "Gemini 4 Carbon", "Gemini 4 Hydrogen", "Gemini 3.5 Flash-Lite"].map((name) => modelPicker.indexOf(name));
    expect(order).not.toContain(-1);
    expect(order).toEqual([...order].sort((a, b) => a - b));
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("esc close"), TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain(TEST_GEMINI_KEY);

    await session.sendText("/logout google");
    await session.waitForText("Signed out of Google.", TIMEOUT);
    expect(existsSync(keyPath)).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);


// Team readiness (tests/tla/team_readiness/TeamPick.tla): fx checks each team
// when the team list loads, never offers a team it knows AI Gateway refuses,
// refuses a team only for a lasting reason, and records each refusal.
/** "garbled" is a 200 whose body is cut off, not a model list. */
type TeamAnswer = number | "ok" | "empty" | "garbled" | Promise<number | "ok" | "empty">;
/** A fixed sequence of answers, or one answer chosen by the bearer token. */
type TeamAnswers = TeamAnswer[] | ((authorization: string | null) => TeamAnswer);

function teamReadinessGateway(answers: Record<string, TeamAnswers>) {
  const asked: Record<string, number> = {};
  const fake = startFakeGateway([fakeGatewayFinalText("TEAM_READY_OK")], { models: async (req) => {
    const team = new URL(req.url).searchParams.get("teamId");
    const models = [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
    if (!team) return models;
    asked[team] = (asked[team] ?? 0) + 1;
    const list = answers[team] ?? ["ok"];
    const answer = await (typeof list === "function"
      ? list(req.headers.get("authorization"))
      : list[Math.min(asked[team]! - 1, list.length - 1)]!);
    if (answer === "ok") return models;
    if (answer === "empty") return [];
    if (answer === "garbled") return new Response('{"object":"list","data":[{"id":', { status: 200, headers: { "content-type": "application/json" } });
    return new Response(JSON.stringify({ error: { message: "refused" } }), { status: answer });
  } });
  return { fake, asked };
}

const SAVED_TEAM: FakeTeam = { id: "team_saved", slug: "saved-team", name: "Saved Team" };
const NEXT_TEAM: FakeTeam = { id: "team_next", slug: "next-team", name: "Next Team" };

async function startTeamReadiness(
  answers: Record<string, TeamAnswers>,
  teams: FakeTeam[] = [SAVED_TEAM, NEXT_TEAM],
  savedTeam = SAVED_TEAM.id,
  oauthOptions: Parameters<typeof startFakeOAuth>[4] = {},
  launchArgs: string[] = [],
  envOverrides: Record<string, string | undefined> = {},
  tracePath?: (testHome: string) => string,
) {
  home = mkdtempSync(join(tmpdir(), "fx-team-readiness-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const traceDir = join(home, "tmp");
  mkdirSync(traceDir, { recursive: true });
  const { fake, asked } = teamReadinessGateway(answers);
  gateway = fake;
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, { teams, ...oauthOptions });
  writeKeyedSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, savedTeam);
  const settingsPath = join(home, ".fx", "settings.json");
  writeFileSync(settingsPath, JSON.stringify({ provider: "gateway", models: { gateway: FAKE_GATEWAY_MODEL } }));
  const beforeAuth = fxLoginStoreSnapshot(home);
  // Without the models URL override fx builds the URL from the base URL, so
  // the fake sees each request's `?teamId=`.
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath?.(home), {
    FX_SOUND: "0",
    TMPDIR: traceDir,
    FX_TEST_GATEWAY_MODELS_URL: undefined,
    ...envOverrides,
  }, undefined, undefined, launchArgs);
  return { asked, settingsPath, beforeAuth, traceDir };
}

/** `/login`, then vercel, then oauth: the team column on the saved login. */
async function openTeamColumnFromLogin(firstSlug: string): Promise<void> {
  await session!.waitForComposer(TIMEOUT);
  await session!.sendText("/login");
  await session!.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
  await session!.sendLiteral("vercel");
  await session!.sendKeys("Enter");
  await session!.waitForText("oauth", TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText(firstSlug, TIMEOUT);
}

/** The team of the login fx chose last in the login store. */
function savedTeamId(testHome: string): string | undefined {
  return storedKeyedFxLogin(testHome)?.team_id;
}

tmuxTest("/login offers a team AI Gateway serves, not a saved team it refuses, and /trace says why", async () => {
  const { settingsPath, traceDir } = await startTeamReadiness({ team_saved: [403], team_next: ["ok"] });
  await openTeamColumnFromLogin("next-team");
  // The refused team is marked before the person picks.
  await session!.waitForPane((pane) => /saved-team.*no access/.test(pane), TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Next Team", TIMEOUT);
  expect(collapsedText(await session!.captureFullScrollback())).not.toContain("cannot use AI Gateway");
  expect(savedTeamId(home!)).toBe("team_next");
  expect(JSON.parse(readFileSync(settingsPath, "utf8")).credential_source).toBe("fx_login");
  await session!.sendText("Use the team fx offered.");
  await session!.waitForReplyAndTurnEnd("TEAM_READY_OK", TIMEOUT);
  expect(gateway!.requests.at(-1)!.headers.get("authorization")).toBe(`Bearer ${LOGIN_TOKEN}`);

  const before = new Set(traceReportNames(traceDir));
  await session!.sendText("/trace");
  const report = await waitForNewTraceReport(traceDir, before);
  const details = report.all("sign_in_event").map((record) => `${record.event} ${record.detail}`);
  expect(details).toContain("team_list outcome=loaded teams=2 pages=1 limited=0");
  expect(details).toContain("team_check team=1 outcome=refused reason=no_access http_status=403 tries=1");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("/login keeps a saved team that AI Gateway was only busy for", async () => {
  await startTeamReadiness({ team_saved: [429, "ok"], team_next: ["ok"] });
  await openTeamColumnFromLogin("next-team");
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Saved Team", TIMEOUT);
  const transcript = collapsedText(await session!.captureFullScrollback());
  expect(transcript).not.toContain("cannot use AI Gateway");
  expect(transcript).not.toContain("could not be validated");
  expect(savedTeamId(home!)).toBe("team_saved");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("/login switches to a team AI Gateway never answers for, with a warning", async () => {
  let trace = "";
  await startTeamReadiness({ team_saved: [503] }, [SAVED_TEAM], SAVED_TEAM.id, {}, [], {}, (testHome) => (trace = join(testHome, "trace.log")));
  await openTeamColumnFromLogin("saved-team");
  await session!.waitForPane((pane) => /saved-team.*AI Gateway busy/.test(pane), TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForPane((pane) => collapsedText(pane).includes(
    "AI Gateway did not answer for Saved Team (HTTP 503). fx switched to it and retries on your next prompt.",
  ), TIMEOUT);
  // The pick's own check keeps the HTTP status in the trace.
  await waitForTrace(trace, "team catalog failed category=gateway_unavailable http_status=503", 5000);
  expect(savedTeamId(home!)).toBe("team_saved");
  await session!.sendText("Answer on the busy team.");
  await session!.waitForReplyAndTurnEnd("TEAM_READY_OK", TIMEOUT);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("picking a team AI Gateway refuses says why and keeps the team list open", async () => {
  const { beforeAuth } = await startTeamReadiness({ team_saved: ["ok"], team_next: [403] });
  await openTeamColumnFromLogin("next-team");
  await session!.waitForPane((pane) => /next-team.*no access/.test(pane), TIMEOUT);
  await session!.sendKeys("Down");
  await session!.sendKeys("Enter");
  await session!.waitForPane((pane) => collapsedText(pane).includes(
    "Next Team (next-team) cannot use AI Gateway: this login has no access to the team (HTTP 403). Choose another team, or ask a team owner for access.",
  ), TIMEOUT);
  // The list stays open, so the next choice is one key away.
  await session!.waitForPane((pane) => pane.includes("saved-team") && pane.includes("next-team"), TIMEOUT);
  expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("when no team can use AI Gateway, one notice gives each reason and the API key stays", async () => {
  const { beforeAuth, settingsPath } = await startTeamReadiness({ team_saved: [403], team_next: ["empty"] });
  await openTeamColumnFromLogin("next-team");
  await session!.waitForPane((pane) => collapsedText(pane).includes("None of your Vercel teams can use AI Gateway with this login."), TIMEOUT);
  const transcript = collapsedText(await session!.captureFullScrollback());
  expect(transcript).toContain("Saved Team: no access (HTTP 403)");
  expect(transcript).toContain("Next Team: no models");
  expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
  expect(JSON.parse(readFileSync(settingsPath, "utf8")).credential_source).toBeUndefined();
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("a team the list marks limited is never offered and never sent to AI Gateway", async () => {
  const limited: FakeTeam = { ...SAVED_TEAM, limited: true, limitedBy: ["scope"], saml: { enforced: true } };
  const { asked } = await startTeamReadiness({ team_next: ["ok"] }, [limited, NEXT_TEAM]);
  await openTeamColumnFromLogin("next-team");
  await session!.waitForPane((pane) => /saved-team.*needs SSO sign-in/.test(pane), TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Next Team", TIMEOUT);
  expect(savedTeamId(home!)).toBe("team_next");
  expect(asked.team_saved ?? 0).toBe(0);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("/login finds the saved team on the second page of teams", async () => {
  const teams: FakeTeam[] = Array.from({ length: 25 }, (_, i) => ({ id: `team_${i + 1}`, slug: `team-${i + 1}`, name: `Team ${i + 1}` }));
  await startTeamReadiness({}, teams, "team_25", { teamsPageSize: 20 });
  // The list opens on the saved team, so its window shows row 25.
  await openTeamColumnFromLogin("team-25");
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Team 25", TIMEOUT);
  expect(savedTeamId(home!)).toBe("team_25");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("Esc while fx checks the teams drops the late answers and changes nothing", async () => {
  let answer!: (value: number | "ok" | "empty") => void;
  const held = new Promise<number | "ok" | "empty">((resolve) => { answer = resolve; });
  const debugTrace = (testHome: string) => join(testHome, "debug-trace.log");
  const { asked, beforeAuth } = await startTeamReadiness(
    { team_saved: [held], team_next: [held] }, undefined, undefined, {}, [], { FX_TRACE_SCOPES: "auth,provider" }, debugTrace,
  );
  await session!.waitForComposer(TIMEOUT);
  await session!.sendText("/login");
  await session!.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
  await session!.sendLiteral("vercel");
  await session!.sendKeys("Enter");
  await session!.waitForText("oauth", TIMEOUT);
  await session!.sendKeys("Enter");
  // The list shows once every team is checked; until then it loads.
  await session!.waitForText("loading teams...", TIMEOUT);
  await session!.waitForPane(() => (asked.team_saved ?? 0) > 0 && (asked.team_next ?? 0) > 0, TIMEOUT);
  await session!.sendKeys("Escape");
  await session!.waitForPane((pane) => !pane.includes("loading teams..."), TIMEOUT);
  answer(403);
  // fx drops the late list once both answers reach it; only then look.
  await session!.waitForPane(() => existsSync(debugTrace(home!)) && readFileSync(debugTrace(home!), "utf8").includes("team list dropped reason=picker_moved"), TIMEOUT);
  const pane = collapsedText(await session!.capturePane());
  expect(pane).not.toContain("saved-team");
  expect(pane).not.toContain("cannot use AI Gateway");
  expect(pane).not.toContain("Changed Vercel team");
  expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("fx teams offers a team AI Gateway serves and marks the one it refuses", async () => {
  await startTeamReadiness({ team_saved: [403], team_next: ["ok"] }, undefined, undefined, {}, ["teams"]);
  // The default is the team AI Gateway serves, not the saved team it refuses.
  await session!.waitForPane((pane) => /saved-team.*no access/.test(pane) && /› 2\. Next Team/.test(pane), TIMEOUT);
  await session!.sendKeys("Enter");
  // `fx teams` exits after the choice, and its pane goes with it.
  expect(await session!.waitForSessionEnd(TIMEOUT)).toBe(true);
  session = null;
  expect(savedTeamId(home!)).toBe("team_next");
}, 60_000);

// Internal Playground is a SAML team that the login is not signed in to: the
// team list marks it `limited` (`scope`), and AI Gateway answers 401 for it.
// Vercel's own way to get a token for it is the device sign-in with
// `team_id` on the verification URL (vercel CLI, reauthenticate.ts).
const PLAYGROUND: FakeTeam = { id: "team_playground", slug: "internal-playground", name: "Internal Playground" };
const LABS: FakeTeam = { id: "team_labs", slug: "labs-team", name: "Labs Team" };

/** A fake `open` and `xdg-open` on PATH that log the URL fx opens. */
function fakeBrowserOpener(testHome: string): { env: Record<string, string>; log: string } {
  const bin = join(testHome, "opener-bin");
  mkdirSync(bin, { recursive: true });
  const log = join(testHome, "opened.log");
  for (const name of ["open", "xdg-open"]) {
    writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "$1" >> '${log}'\nexit 0\n`);
    chmodSync(join(bin, name), 0o700);
  }
  return { env: { PATH: `${bin}${delimiter}${process.env.PATH ?? ""}`, FX_NO_OPEN_BROWSER: undefined as unknown as string }, log };
}

/** `labsLost`: a SAML grant belongs to one login, so the new login loses
 * Labs Team, which the old one could use, as a real step-up did.
 * `newLoginAnswer`: what AI Gateway answers for Internal Playground with the
 * new login once the sign-in lifts its limit. */
async function startPlaygroundCase(ssoLiftsLimit: boolean, labsLost = false, newLoginAnswer: number | "ok" = "ok", newLoginTeamsHeld?: Promise<void>) {
  let approved = false;
  const newLogin = (authorization: string | null) => authorization === `Bearer ${ACQUIRED_LOGIN_TOKEN}`;
  const limitedFor = (authorization: string | null) => !(ssoLiftsLimit && newLogin(authorization));
  const labsLimitedFor = (authorization: string | null) => labsLost && newLogin(authorization);
  const teamsNow = (authorization: string | null): FakeTeam[] => [
    limitedFor(authorization) ? { ...PLAYGROUND, limited: true, limitedBy: ["scope"], saml: { enforced: true } } : { ...PLAYGROUND, saml: { enforced: true } },
    labsLimitedFor(authorization) ? { ...LABS, limited: true, limitedBy: ["scope"], saml: { enforced: true } } : LABS,
  ];
  const teamsFor = (authorization: string | null): FakeTeam[] | Promise<FakeTeam[]> =>
    newLoginTeamsHeld && newLogin(authorization) ? newLoginTeamsHeld.then(() => teamsNow(authorization)) : teamsNow(authorization);
  const tempHome = mkdtempSync(join(tmpdir(), "fx-team-sso-opener-"));
  const opener = fakeBrowserOpener(tempHome);
  const started = await startTeamReadiness(
    {
      team_playground: (authorization) => (limitedFor(authorization) ? 401 : newLogin(authorization) ? newLoginAnswer : "ok"),
      team_labs: (authorization) => (labsLimitedFor(authorization) ? 401 : "ok"),
    },
    teamsNow(null),
    PLAYGROUND.id,
    { teamsFor, approveDeviceCode: () => approved },
    [],
    opener.env,
  );
  return { ...started, opener, tempHome, approve: () => { approved = true; } };
}

tmuxTest("an SSO sign-in that costs another team's access names that team", async () => {
  const { approve, tempHome } = await startPlaygroundCase(true, true);
  try {
    await openTeamColumnFromLogin("labs-team");
    await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    await session!.sendKeys("Up");
    await session!.sendKeys("Enter");
    await session!.waitForText("TEST-CODE", TIMEOUT);
    approve();
    await session!.waitForText("Changed Vercel team to Internal Playground", TIMEOUT);
    expect(collapsedText(await session!.captureFullScrollback())).toContain(
      "With the new login, fx cannot use this team as before: Labs Team (labs-team): needs SSO sign-in.",
    );
    expect(savedTeamId(home!)).toBe(PLAYGROUND.id);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

tmuxTest("a sign-in whose browser opener hangs, then fails, shows its code and link without waiting for it", async () => {
  const { approve, tempHome } = await startPlaygroundCase(true);
  // The opener waits until the test lets it go, then fails, as one that
  // finds no browser does.
  const held = join(tempHome, "opener-held");
  mkdirSync(held);
  for (const name of ["open", "xdg-open"]) {
    writeFileSync(
      join(tempHome, "opener-bin", name),
      `#!/bin/sh\n: > '${held}/started'\ni=0\nwhile [ ! -f '${held}/release' ] && [ "$i" -lt 1000 ]; do sleep 0.01; i=$((i + 1)); done\n: > '${held}/done'\nexit 1\n`,
    );
  }
  try {
    await openTeamColumnFromLogin("labs-team");
    await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    await session!.sendKeys("Up");
    await session!.sendKeys("Enter");
    await session!.waitForPane(() => existsSync(join(held, "started")), TIMEOUT);
    // The opener still waits, and the sign-in already shows its code.
    await session!.waitForText("TEST-CODE", TIMEOUT);
    expect(existsSync(join(held, "done"))).toBe(false);
    writeFileSync(join(held, "release"), "");
    await session!.waitForPane(() => existsSync(join(held, "done")), TIMEOUT);
    // The open failed: the code and its link stay to copy.
    await session!.waitForText("TEST-CODE", TIMEOUT);
    expect((await session!.capturePaneEscapes()).match(/\x1b\]8;id=fx-vercel-auth;([^\x1b]+)\x1b/)).not.toBeNull();
    approve();
    await session!.waitForText("Changed Vercel team to Internal Playground", TIMEOUT);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

tmuxTest("choosing a SAML team opens its SSO sign-in, waits, and selects it with no second /login", async () => {
  const { opener, approve, traceDir, tempHome } = await startPlaygroundCase(true);
  try {
    await openTeamColumnFromLogin("labs-team");
    await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    // The team that works is offered; the person goes up to the SAML team.
    await session!.sendKeys("Up");
    await session!.sendKeys("Enter");
    await session!.waitForPane((pane) => collapsedText(pane).includes(
      "Internal Playground (internal-playground) uses SAML single sign-on. Sign in with SSO on the Vercel page, then approve fx. The current team stays until then; Esc cancels.",
    ), TIMEOUT);
    // A link stays on screen in case the browser did not open, and it asks
    // for the team too.
    await session!.waitForText("TEST-CODE", TIMEOUT);
    const linked = (await session!.capturePaneEscapes()).match(/\x1b\]8;id=fx-vercel-auth;([^\x1b]+)\x1b/);
    expect(new URL(linked![1]!).searchParams.get("team_id")).toBe(PLAYGROUND.id);
    // The opener creates its log before it writes the URL line in it.
    await session!.waitForPane(() => existsSync(opener.log) && readFileSync(opener.log, "utf8").includes("\n"), TIMEOUT);
    const opened = new URL(readFileSync(opener.log, "utf8").trim().split("\n")[0]!);
    expect(opened.searchParams.get("team_id")).toBe(PLAYGROUND.id);
    expect(opened.searchParams.get("code")).toBe("TEST-CODE");
    approve();
    await session!.waitForText("Changed Vercel team to Internal Playground", TIMEOUT);
    const saved = savedFxLogin(home!);
    expect(saved.team_id).toBe(PLAYGROUND.id);
    expect(saved.access_token).toBe(ACQUIRED_LOGIN_TOKEN);
    expect(oauth!.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(1);
    await session!.sendText("Answer on Internal Playground.");
    await session!.waitForReplyAndTurnEnd("TEAM_READY_OK", TIMEOUT);
    expect(gateway!.requests.at(-1)!.headers.get("authorization")).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);

    const before = new Set(traceReportNames(traceDir));
    await session!.sendText("/trace");
    const report = await waitForNewTraceReport(traceDir, before);
    const details = report.all("sign_in_event").map((record) => `${record.event} ${record.detail}`);
    expect(details).toContain("team_check team=1 outcome=needs_sso reason=limited_scope http_status=0 tries=0");
    expect(details).toContain("team_sso outcome=selected");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

// A request's expired login opens the Vercel sign-in, which ends on the team
// list; then a subagent's report queues behind the request. A SAML team's
// sign-in would change the login under that queued work, so its pick waits, as
// a pick of any other team does.
tmuxTest("choosing a SAML team after a sign-in waits while queued work waits", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-team-sso-queued-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const childReplies = Promise.withResolvers<void>();
  let mainRequests = 0;
  gateway = startDynamicFakeGateway(async (body) => {
    if (!body.includes("TEAM_QUEUED_USER")) {
      await childReplies.promise;
      return fakeGatewayFinalText("CHILD_DONE");
    }
    mainRequests += 1;
    if (mainRequests === 1) {
      return fakeGatewayToolCall("main_child", "subagent", { request: { action: "message", agent: "child", message: "CHILD_TASK answer at once" } });
    }
    return new Response(JSON.stringify({ error: { message: "token expired" } }), { status: 401, headers: { "content-type": "application/json" } });
  }, {
    models: (req) => {
      const team = new URL(req.url).searchParams.get("teamId");
      if (team === PLAYGROUND.id) return new Response(JSON.stringify({ error: { message: "refused" } }), { status: 401 });
      return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
    },
  });
  // The refresh token is refused, so the 401 opens a sign-in.
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Infinity, {
    rejectRefreshGrant: true,
    teams: [{ ...PLAYGROUND, limited: true, limitedBy: ["scope"], saml: { enforced: true } }, LABS],
  });
  writeSeededFxLogin(home, Date.now() + 3_600_000, oauth.issuerUrl, LABS.id);
  const tracePath = join(home, "trace.log");
  session = await startFx(home, stderrPath, gateway, oauth.issuerUrl, tracePath, {
    AI_GATEWAY_API_KEY: undefined,
    FX_TRACE_SCOPES: "host,ui",
    FX_PERMISSION_MODE: "full-access",
    FX_TEST_GATEWAY_MODELS_URL: undefined,
  });
  try {
    await session.waitForComposer(TIMEOUT);
    await session.sendText("TEAM_QUEUED_USER start the child");
    await session.waitForText("Choose a team to finish setup", TIMEOUT);
    await session.waitForPane((pane) => /Internal Playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    // fx queues the report on main before it traces the delivery.
    childReplies.resolve();
    await session.waitForPane(() => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("child_delivery_posted"), TIMEOUT);

    await session.sendKeys("Up");
    await session.sendKeys("Enter");
    // The sign-in wait's row covers the status note, so read it from the trace.
    await session.waitForPane(() => readFileSync(tracePath, "utf8").includes(
      "status note topic=provider tone=neutral body=Provider switching is unavailable until active and queued work finishes.",
    ), TIMEOUT);
    const pane = await session.capturePane();
    expect(pane).toMatch(/› Internal Playground.*needs SSO sign-in/);
    expect(collapsedText(await session.captureFullScrollback())).not.toContain("uses SAML single sign-on");
    // The one device sign-in is the one the expired login opened.
    expect(oauth.requests.filter((request) => request.path === "/oauth/device")).toHaveLength(1);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    childReplies.resolve();
  }
}, 60_000);

tmuxTest("an SSO sign-in that leaves the team limited keeps the old login and says so", async () => {
  const { approve, beforeAuth, tempHome } = await startPlaygroundCase(false);
  try {
    await openTeamColumnFromLogin("labs-team");
    await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    await session!.sendKeys("Up");
    await session!.sendKeys("Enter");
    await session!.waitForText("TEST-CODE", TIMEOUT);
    approve();
    await session!.waitForPane((pane) => collapsedText(pane).includes(
      "The sign-in finished, but Vercel still limits Internal Playground (internal-playground) for this login. Ask a team owner to check your SAML access. The current team is unchanged.",
    ), TIMEOUT);
    expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
    // fx revokes the login it did not keep: its refresh and access tokens.
    expect(oauth!.requests.filter((request) => request.path === "/oauth/revoke")).toHaveLength(2);
    // A login fx revokes checks no other team.
    expect(newLoginModelRequests()).toBe(0);
    expect(collapsedText(await session!.captureFullScrollback())).not.toContain("Changed Vercel team");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

/** Model list requests fx sent with the sign-in's new login. */
function newLoginModelRequests(): number {
  return gateway!.modelRequests.filter((request) => request.headers.get("authorization") === `Bearer ${ACQUIRED_LOGIN_TOKEN}`).length;
}

/** Picks Internal Playground, approves its SSO sign-in, waits until `ended`,
 * and returns the `/trace` rows about Internal Playground's checks. */
async function signInToPlayground(approve: () => void, traceDir: string, ended: (pane: string) => boolean): Promise<string[]> {
  await openTeamColumnFromLogin("labs-team");
  await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
  await session!.sendKeys("Up");
  await session!.sendKeys("Enter");
  await session!.waitForText("TEST-CODE", TIMEOUT);
  approve();
  await session!.waitForPane((pane) => ended(collapsedText(pane)), TIMEOUT);
  // A refusal keeps the team list open; close it so /trace reaches the composer.
  if ((await session!.capturePane()).includes("labs-team")) {
    await session!.sendKeys("Escape");
    await session!.waitForPane((pane) => !pane.includes("labs-team"), TIMEOUT);
  }
  const before = new Set(traceReportNames(traceDir));
  await session!.sendText("/trace");
  const report = await waitForNewTraceReport(traceDir, before);
  return report.all("sign_in_event")
    .map((record) => `${record.event} ${record.detail}`)
    .filter((detail) => detail.startsWith("team_check team=1 ") && !detail.includes("outcome=needs_sso"));
}

tmuxTest("an SSO sign-in whose new login AI Gateway refuses checks no other team and records the team once", async () => {
  const { approve, beforeAuth, traceDir, tempHome } = await startPlaygroundCase(true, false, 403);
  try {
    const rows = await signInToPlayground(approve, traceDir, (pane) => pane.includes(
      "Internal Playground (internal-playground) cannot use AI Gateway: this login has no access to the team (HTTP 403).",
    ));
    expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
    // fx revokes the login it did not keep: its refresh and access tokens.
    expect(oauth!.requests.filter((request) => request.path === "/oauth/revoke")).toHaveLength(2);
    // Only the team's own check; Labs Team is not asked with a login fx revokes.
    expect(newLoginModelRequests()).toBe(1);
    expect(rows).toEqual(["team_check team=1 outcome=refused reason=no_access http_status=403 tries=1"]);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

tmuxTest("an SSO sign-in that AI Gateway is busy for keeps the login and records the team once", async () => {
  const { approve, traceDir, tempHome } = await startPlaygroundCase(true, false, 503);
  try {
    const rows = await signInToPlayground(approve, traceDir, (pane) => pane.includes("Changed Vercel team to Internal Playground"));
    expect(savedTeamId(home!)).toBe(PLAYGROUND.id);
    // The sign-in's own check, with every try, and no second row with tries=0.
    expect(rows).toEqual(["team_check team=1 outcome=busy reason=passing http_status=503 tries=2"]);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

tmuxTest("Esc during the SSO sign-in stops it, and a late approval changes nothing", async () => {
  const { approve, beforeAuth, tempHome } = await startPlaygroundCase(true);
  try {
    await openTeamColumnFromLogin("labs-team");
    await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    await session!.sendKeys("Up");
    await session!.sendKeys("Enter");
    await session!.waitForText("TEST-CODE", TIMEOUT);
    await session!.sendKeys("Escape");
    await session!.waitForComposer(TIMEOUT);
    approve();
    await session!.sendText("/status");
    await session!.waitForText("Auth", TIMEOUT);
    expect(collapsedText(await session!.captureFullScrollback())).not.toContain("Changed Vercel team");
    expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  } finally {
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

/** The fx login's revocations at the fake issuer: each one's token kind and
 * whether it named a token the issuer granted. */
function loginRevocations(): Array<{ tokenTypeHint: string; validForm: boolean }> {
  return oauth!.requests.filter((request) => request.path === "/oauth/revoke").map((request) => (request as { revocation?: { tokenTypeHint: string; validForm: boolean } }).revocation!);
}

/** Esc while fx lists the teams with a login Vercel just granted: fx keeps
 * the old login and revokes the new one at the issuer, without a notice. */
async function cancelGrantedSignIn(approve: () => void, beforeAuth: Record<string, string> | null, release: () => void): Promise<void> {
  await session!.waitForText("TEST-CODE", TIMEOUT);
  approve();
  await session!.waitForPane(() => oauth!.requests.some((request) => request.path === "/v2/teams" && request.authorization === `Bearer ${ACQUIRED_LOGIN_TOKEN}`), TIMEOUT);
  await session!.sendKeys("Escape");
  // The composer shows under the sign-in box too, so wait for the box to go
  // before the team list answers, or the sign-in could finish first.
  await session!.waitForPane((pane) => !pane.includes("TEST-CODE"), TIMEOUT);
  await session!.waitForComposer(TIMEOUT);
  release();
  await session!.waitForPane(() => loginRevocations().length >= 2, TIMEOUT);
  expect(loginRevocations().map((revocation) => revocation.tokenTypeHint).sort()).toEqual(["access_token", "refresh_token"]);
  expect(loginRevocations().every((revocation) => revocation.validForm)).toBe(true);
  if (beforeAuth === null) expect(anyFxLoginStored(home!)).toBe(false);
  else expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
  // Nothing stays kept once the issuer confirmed both revocations.
  const kept = join(home!, ".fx", "auth-revocations.json");
  await session!.waitForPane(() => !existsSync(kept) || !readFileSync(kept, "utf8").includes("acquired-refresh-token"), TIMEOUT);
  const transcript = collapsedText(await session!.captureFullScrollback());
  expect(transcript).not.toContain("remote revocation could not be confirmed");
  expect(transcript).not.toContain("Signed in to Vercel.");
  expect(transcript).not.toContain("Changed Vercel team");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}

tmuxTest("Esc after Vercel granted an SSO sign-in revokes that new login and keeps the old one", async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  const { approve, beforeAuth, tempHome } = await startPlaygroundCase(true, false, "ok", held);
  try {
    await openTeamColumnFromLogin("labs-team");
    await session!.waitForPane((pane) => /internal-playground.*needs SSO sign-in/.test(pane), TIMEOUT);
    await session!.sendKeys("Up");
    await session!.sendKeys("Enter");
    await cancelGrantedSignIn(approve, beforeAuth, release);
  } finally {
    release();
    rmSync(tempHome, { recursive: true, force: true });
  }
}, 60_000);

tmuxTest("Esc after Vercel granted a /login revokes the new login", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-login-cancel-granted-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  let approved = false;
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
    teamsFor: async () => { await held; return [SAVED_TEAM]; },
    approveDeviceCode: () => approved,
  });
  try {
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await cancelGrantedSignIn(() => { approved = true; }, null, release);
  } finally {
    release();
  }
}, 60_000);

tmuxTest("Esc while the /login token request is on the wire ends the sign-in at once and saves nothing", async () => {
  home = mkdtempSync(join(tmpdir(), "fx-tui-login-cancel-held-poll-"));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  gateway = startFakeGateway([]);
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
    teams: [SAVED_TEAM],
    tokenGate: held,
  });
  try {
    session = await startFx(home, stderrPath, gateway, oauth.issuerUrl);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex") && pane.includes("grok"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("TEST-CODE", TIMEOUT);
    await session.waitForPane(() => oauth!.requests.some((request) => request.path === "/oauth/token"), TIMEOUT);

    // The cancel never waits for the poll; the strict input loop guard ends
    // fx on a wait there.
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("TEST-CODE"), TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // The cancel stopped the request on the wire, so the answer Vercel sends
    // now reaches nothing, and fx asks no more.
    release();
    await session.sendText("/status");
    await session.waitForText("Auth", TIMEOUT);
    expect(oauth.requests.filter((request) => request.path === "/oauth/token")).toHaveLength(1);
    expect(existsSync(join(home, ".fx", "auth.json"))).toBe(false);
    const transcript = collapsedText(await session.captureFullScrollback());
    expect(transcript).not.toContain("Signed in to Vercel.");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    release();
  }
}, 60_000);

tmuxTest("a team whose model list comes back unreadable is busy, not refused", async () => {
  await startTeamReadiness({ team_saved: ["garbled"], team_next: ["ok"] });
  await openTeamColumnFromLogin("next-team");
  // A 200 that fx cannot read is no answer: the team is asked again, then marked busy.
  await session!.waitForPane((pane) => /saved-team.*AI Gateway busy/.test(pane), TIMEOUT);
  const transcript = collapsedText(await session!.captureFullScrollback());
  expect(transcript).not.toContain("refused by AI Gateway");
  expect(transcript).not.toContain("cannot use AI Gateway");
  // The saved team stays the default, so Enter keeps it.
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Saved Team", TIMEOUT);
  // The pick's own request is unreadable too, so fx switches and warns.
  await session!.waitForPane((pane) => collapsedText(pane).includes("fx could not reach AI Gateway to check Saved Team."), TIMEOUT);
  expect(savedTeamId(home!)).toBe("team_saved");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("a team page larger than 1 MiB still lists its teams", async () => {
  // Full team objects carry many fields; 20 of them can pass 1 MiB.
  const padded = (team: FakeTeam, n: number) => ({ ...team, description: `${n} ` + "x".repeat(60_000) }) as unknown as FakeTeam;
  const teams = [padded(SAVED_TEAM, 0), ...Array.from({ length: 19 }, (_, n) => padded({ id: `team_pad${n}`, slug: `pad-${n}`, name: `Pad ${n}` }, n + 1))];
  expect(JSON.stringify({ teams }).length).toBeGreaterThan(1024 * 1024);
  await startTeamReadiness({ team_saved: ["ok"] }, teams);
  await openTeamColumnFromLogin("saved-team");
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Saved Team", TIMEOUT);
  expect(collapsedText(await session!.captureFullScrollback())).not.toContain("temporarily unavailable");
  expect(savedTeamId(home!)).toBe("team_saved");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("/login opens on a saved team past the first 128 teams and keeps it on Enter", async () => {
  const teams: FakeTeam[] = Array.from({ length: 150 }, (_, i) => ({ id: `team_${i + 1}`, slug: `team-${i + 1}`, name: `Team ${i + 1}` }));
  await startTeamReadiness({}, teams, "team_140", { teamsPageSize: 20 });
  await openTeamColumnFromLogin("team-140");
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Team 140 (team-140).", TIMEOUT);
  expect(savedTeamId(home!)).toBe("team_140");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

/** `fx teams` on a saved team that AI Gateway answers `status` (503 by
 * default) for. */
async function runTeamsOnBusyTeam(provider: "gateway" | "codex", status = 503) {
  home = mkdtempSync(join(tmpdir(), "fx-cli-teams-busy-"));
  gateway = startFakeGateway([], {
    models: (request) => new URL(request.url).searchParams.get("teamId") === "team_busy"
      ? new Response("unavailable", { status })
      : [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
  });
  oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
    teams: [{ id: "team_busy", slug: "busy-team", name: "Busy Team" }, { id: "team_ok", slug: "ok-team", name: "Ok Team" }],
  });
  writeKeyedSeededFxLogin(home, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_busy");
  const settingsPath = join(home, ".fx", "settings.json");
  writeFileSync(settingsPath, JSON.stringify({ provider, models: { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" } }));
  const beforeAuth = fxLoginStoreSnapshot(home);
  const tracePath = join(home, "trace.log");
  const result = await runFx(["teams"], {
    env: {
      HOME: home,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "auth",
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      FX_MODEL: undefined,
      FX_SOUND: "0",
    },
    // Enter takes the default row: the saved team, which AI Gateway may serve.
    stdin: "\n",
    timeoutMs: TIMEOUT,
  });
  // The pick's own check keeps the HTTP status in the trace.
  const trace = readFileSync(tracePath, "utf8");
  const traced = trace.includes("team catalog failed category=gateway_unavailable http_status=503");
  return { result, beforeAuth, settingsPath, traced, trace };
}

test("fx teams switches to a team AI Gateway is only busy for, with a warning", async () => {
  const { result, traced } = await runTeamsOnBusyTeam("gateway");
  expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
  expect(traced).toBe(true);
  expect(result.stdout).toContain("Busy Team (busy-team) (AI Gateway busy)");
  expect(result.stdout).toContain("Selected Vercel team: Busy Team (busy-team).");
  expect(result.stderr).toContain("AI Gateway did not answer for busy-team (HTTP 503). fx switched to it and retries on your next prompt.");
  expect(savedTeamId(home!)).toBe("team_busy");
  expect(savedCredentialSource(home!)).toBe("fx_login");
}, 60_000);

test("fx teams writes the list check's refusal to FX_TRACE_LOG", async () => {
  const { result, trace } = await runTeamsOnBusyTeam("gateway", 403);
  // The list refuses the saved team, so Enter takes the team AI Gateway serves.
  expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
  expect(result.stdout).toContain("Busy Team (busy-team) (no access");
  expect(savedTeamId(home!)).toBe("team_ok");
  // The row names the team by its place in the list, never by its id or name.
  expect(trace).toContain("team check team=1 outcome=refused reason=no_access http_status=403 tries=1");
}, 60_000);

test("fx teams keeps the team and the provider when the switch to AI Gateway gets no answer", async () => {
  const { result, beforeAuth, settingsPath, traced } = await runTeamsOnBusyTeam("codex");
  expect(result.code).toBe(1);
  expect(traced).toBe(true);
  expect(result.stderr).toContain("fx teams: AI Gateway did not answer for busy-team (HTTP 503), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged.");
  expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
  expect(JSON.parse(readFileSync(settingsPath, "utf8")).provider).toBe("codex");
}, 60_000);

tmuxTest("a 401 on one team marks that team and never says to sign in again", async () => {
  await startTeamReadiness({ team_saved: [401], team_next: ["ok"] });
  await openTeamColumnFromLogin("next-team");
  await session!.waitForPane((pane) => /saved-team.*no access \(HTTP 401\)/.test(pane), TIMEOUT);
  await session!.sendKeys("Enter");
  await session!.waitForText("Changed Vercel team to Next Team", TIMEOUT);
  const transcript = collapsedText(await session!.captureFullScrollback());
  expect(transcript).not.toContain("/login");
  expect(transcript).not.toContain("sign in again");
  expect(savedTeamId(home!)).toBe("team_next");
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

tmuxTest("a 401 on every team says the login is refused and to run /login", async () => {
  const { beforeAuth } = await startTeamReadiness({ team_saved: [401], team_next: [401] });
  await openTeamColumnFromLogin("next-team");
  await session!.waitForPane((pane) => collapsedText(pane).includes(
    "AI Gateway did not accept this fx login for any team (HTTP 401). Run /login to sign in again.",
  ), TIMEOUT);
  expect(fxLoginStoreSnapshot(home!)).toEqual(beforeAuth);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}, 60_000);

test("waitForDisplayedSubscriptionLoginUrl waits past a mid-repaint snapshot until one capture holds both label and OSC 8 link", async () => {
  const prefix = "http://127.0.0.1:53688/oauth/authorize?";
  const fullUrl = `${prefix}response_type=code&state=abc123`;
  const frame2 = [
    "Sign in with Codex",
    `  Open   \x1b]8;id=fx-codex-auth;${fullUrl}\x1b\\Authorize with Codex\x1b]8;;\x1b\\`,
  ].join("\n");
  // Simulates macOS 1,024-byte PTY chunk 1 of frame 3: row 21 overwritten by
  // progress text and row 27 truncated inside the OSC 8 URL before ST (\x1b\\).
  const midFrame3 = [
    "● refuser was cancelled",
    "• Generating (0s) (↑93 ↓5)",
    "Sign in with Codex",
    `  Open   \x1b]8;id=fx-codex-auth;${prefix}response_type=co`,
  ].join("\n");
  const labelWithoutLink = "Sign in with Codex\n  Open   Authorize with Codex";
  const linkWithoutLabel = `Sign in with Codex\n  Open   \x1b]8;id=fx-codex-auth;${fullUrl}\x1b\\pending\x1b]8;;\x1b\\`;
  const plainUrlAfterOtherLink = [
    "Sign in with Codex",
    `  \x1b]8;;https://other.example\x1b\\other\x1b]8;;\x1b\\ ${fullUrl} Authorize with Codex`,
  ].join("\n");
  const truncatedBeforeLaterLink = [
    "Sign in with Codex",
    `  Open   \x1b]8;id=fx-codex-auth;${prefix}response_type=co`,
    `  \x1b]8;;https://other.example\x1b\\other\x1b]8;;\x1b\\ Authorize with Codex`,
  ].join("\n");
  const fullFrame3 = [
    "● refuser was cancelled",
    "• Generating (0s) (↑93 ↓5)",
    "Sign in with Codex",
    `  Open   \x1b]8;id=fx-codex-auth;${fullUrl}\x1b\\Authorize with Codex\x1b]8;;\x1b\\`,
  ].join("\n");

  expect(extractDisplayedSubscriptionLoginUrl(frame2, "Authorize with Codex", prefix)).toBe(fullUrl);

  const snapshots = [
    midFrame3,
    labelWithoutLink,
    linkWithoutLabel,
    plainUrlAfterOtherLink,
    truncatedBeforeLaterLink,
    fullFrame3,
  ];
  let escapeCalls = 0;
  const scripted = {
    async capturePaneEscapes() {
      const idx = Math.min(escapeCalls, snapshots.length - 1);
      escapeCalls += 1;
      return snapshots[idx]!;
    },
  };

  const url = await waitForDisplayedSubscriptionLoginUrl(
    scripted,
    "Authorize with Codex",
    prefix,
    1_000,
    0,
  );
  expect(url).toBe(fullUrl);
  expect(escapeCalls).toBe(snapshots.length);

  // Google and Grok labels work through the same extractor.
  const googlePrefix = "http://127.0.0.1:53688/o/oauth2/v2/auth?";
  const googleUrl = `${googlePrefix}client_id=test&state=xyz`;
  expect(
    extractDisplayedSubscriptionLoginUrl(
      `Sign in with Google\n  Open   \x1b]8;id=fx-google-auth;${googleUrl}\x1b\\Continue with Google\x1b]8;;\x1b\\`,
      "Continue with Google",
      googlePrefix,
    ),
  ).toBe(googleUrl);

  // Timeout error must name the missing label.
  const alwaysMissing = {
    async capturePaneEscapes() {
      return "Sign in with Grok\n  Open   Authorize with Grok";
    },
  };
  await expect(
    waitForDisplayedSubscriptionLoginUrl(
      alwaysMissing,
      "Authorize with Grok",
      "http://127.0.0.1:53688/oauth2/authorize?",
      5,
      0,
    ),
  ).rejects.toThrow("Authorize with Grok");
});

/// A fake Codex server that records the sign-in and body of every request.
/// Its turns answer from `replies` in order: a string is the reply's text, and
/// `{ shell }` is a shell call that writes over an existing file, so auto mode
/// reviews it. A review is cleared; a title gets no usable title.
function startFakeCodexInstance(replies: Array<string | { shell: string }>) {
  const accessToken = chatgptAccessToken("acct_instances");
  const requests: Array<{ path: string; authorization: string | null; body: string }> = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      const body = request.method === "POST" ? await request.text() : "";
      requests.push({ path, authorization: request.headers.get("authorization"), body });
      if (path === "/models") {
        return Response.json({ models: [
          { slug: "gpt-5.6-sol", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "high" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
          { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "medium" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
        ] });
      }
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      if (body.includes('"name":"permission_decision"')) {
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_permission","name":"permission_decision"}}\n\n' +
            'data: {"type":"response.function_call_arguments.done","output_index":0,"arguments":"{\\"risk\\":\\"low\\",\\"decision\\":\\"clear\\",\\"rationale\\":\\"The user requested this harmless command.\\"}"}\n\n' +
            'data: {"type":"response.completed","response":{"id":"gen_review","status":"completed","usage":{"input_tokens":8,"output_tokens":3}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      const reply = replies.shift();
      if (reply === undefined) return new Response("unexpected request", { status: 500 });
      if (typeof reply !== "string") {
        const args = JSON.stringify({ request: { action: "run", command: reply.shell, yield_time_ms: 30000 } });
        return new Response(
          'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_shell","name":"shell"}}\n\n' +
            `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 0, arguments: args })}\n\n` +
            'data: {"type":"response.completed","response":{"id":"gen_shell","status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: reply })}\n\n` +
          'data: {"type":"response.completed","response":{"id":"gen_text","status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    accessToken,
    requests,
    env: {
      FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${baseUrl}/responses`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${baseUrl}/models`,
    },
    stop() { server.stop(true); },
  };
}

/// Every place the fake AI Gateway saw `secret`: a request's headers or body.
function gatewaySawSecret(fake: ReturnType<typeof startFakeGateway>, gets: Array<{ authorization: string | null }>, secret: string): string[] {
  const seen: string[] = [];
  const lists = {
    turn: fake.requests,
    title: fake.titleRequests,
    review: fake.classifierRequests,
    confirmation: fake.confirmationRequests,
    evaluation: fake.evaluationRequests,
  };
  for (const [kind, list] of Object.entries(lists)) {
    for (const request of list) {
      if (request.body.includes(secret) || [...request.headers.values()].some((value) => value.includes(secret))) seen.push(kind);
    }
  }
  for (const request of fake.modelRequests) {
    if ([...request.headers.values()].some((value) => value.includes(secret))) seen.push("models");
  }
  for (const request of gets) if (request.authorization?.includes(secret)) seen.push("get");
  return seen;
}

/// Starts fx with its first instance on `first` and shows a second instance
/// with a fresh session on the other provider: the second resumes a session
/// `fx ask` saved there, then `/new` starts one that keeps its provider. AI
/// Gateway signs in with ENV_TOKEN and Codex with the fake Codex's ChatGPT
/// token. Returns once the second instance's new session waits for a prompt.
async function showInstanceBesideFirst(
  first: "codex" | "gateway",
  replies: { gateway: FakeGatewayResponse[]; codex: Array<string | { shell: string }> },
  auto = false,
) {
  const other = first === "codex" ? "gateway" : "codex";
  home = mkdtempSync(join(tmpdir(), `fx-tui-instance-beside-${first}-`));
  stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(home, "trace.log");
  const workspace = join(home, "workspace");
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "instance-review.txt"), "before\n");
  const gets: Array<{ authorization: string | null }> = [];
  gateway = startFakeGateway(other === "gateway" ? [fakeGatewayFinalText("GATEWAY_SEED_REPLY"), ...replies.gateway] : replies.gateway, {
    usage: (_url, request) => {
      gets.push({ authorization: request.headers.get("authorization") });
      return null;
    },
  });
  const codex = startFakeCodexInstance(other === "codex" ? ["CODEX_SEED_REPLY", ...replies.codex] : replies.codex);
  codexInstance = codex;
  writeSeededChatGptLogin(home, codex.accessToken);
  const models = { gateway: FAKE_GATEWAY_MODEL, codex: "gpt-5.6-sol" };
  const settingsPath = join(home, ".fx", "settings.json");
  writeFileSync(settingsPath, JSON.stringify({ provider: other, models }) + "\n", { mode: 0o600 });
  const seeded = await runFx(["ask", "--json", `Save the ${other} session.`], {
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: ENV_TOKEN,
      VERCEL_OIDC_TOKEN: undefined,
      FX_MODEL: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      ...codex.env,
    },
    timeoutMs: TIMEOUT,
  });
  expect(seeded.code, `stdout: ${seeded.stdout}\nstderr: ${seeded.stderr}`).toBe(0);
  expect(seeded.stdout).toContain(other === "codex" ? "CODEX_SEED_REPLY" : "GATEWAY_SEED_REPLY");
  writeFileSync(settingsPath, JSON.stringify({ provider: first, models }) + "\n", { mode: 0o600 });
  // Only what the TUI sends counts.
  const seen = {
    gatewayTurns: gateway.requests.length,
    gatewayTitles: gateway.titleRequests.length,
    codexRequests: codex.requests.length,
  };

  session = await startFx(home, stderrPath, gateway, undefined, tracePath, {
    ...codex.env,
    FX_MODEL: undefined,
    FX_PERMISSION_MODE: auto ? "auto" : undefined,
    FX_TRACE_SCOPES: "session,permission",
  }, workspace);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/launch");
  await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/resume");
  await session.waitForPane((pane) => pane.includes("Sessions") && /\bturns?\b/.test(pane), TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("» session resumed:", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
  await session.sendText("/new");
  await readStatusPanel(session, TIMEOUT, (panel) =>
    panel.fields.Model === (other === "codex" ? "gpt-5.6-sol" : FAKE_GATEWAY_MODEL) &&
    panelSession(panel).saved === false);
  await closeStatusPanel(session, TIMEOUT);
  return {
    fx: session,
    codex,
    tracePath,
    workspace,
    gatewayTurns: () => gateway!.requests.slice(seen.gatewayTurns),
    gatewayTitles: () => gateway!.titleRequests.slice(seen.gatewayTitles),
    codexRequests: () => codex.requests.slice(seen.codexRequests),
    gatewaySaw: (secret: string) => gatewaySawSecret(gateway!, gets, secret),
  };
}

function codexSawSecret(requests: Array<{ authorization: string | null; body: string }>, secret: string): number {
  return requests.filter((request) => request.authorization?.includes(secret) || request.body.includes(secret)).length;
}

// The title of an instance's first prompt uses its own provider: Codex
// refuses the AI Gateway key, so a title request there would never leave fx.
tmuxTest(
  "an AI Gateway instance beside a Codex first instance titles its session on AI Gateway",
  async () => {
    const shown = await showInstanceBesideFirst("codex", { gateway: [fakeGatewayFinalText("GATEWAY_INSTANCE_REPLY")], codex: [] });

    await shown.fx.sendText("Name this chat on AI Gateway.");
    await shown.fx.waitForReplyAndTurnEnd("GATEWAY_INSTANCE_REPLY", TIMEOUT);
    await waitForTrace(shown.tracePath, "event=title_generation_done");

    expect(shown.gatewayTurns()).toHaveLength(1);
    expect(shown.gatewayTitles().map((request) => request.headers.get("ai-language-model-id"))).toEqual(["openai/gpt-5.6-luna"]);
    expect(shown.gatewayTitles().map((request) => request.headers.get("authorization"))).toEqual([`Bearer ${ENV_TOKEN}`]);
    expect(shown.codexRequests().filter((request) => request.path === "/responses")).toHaveLength(0);
    expect(codexSawSecret(shown.codexRequests(), ENV_TOKEN)).toBe(0);
    expect(readFileSync(shown.tracePath, "utf8")).not.toContain("CodexSubscriptionCredentialRequired");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  90_000,
);

// The reverse; AI Gateway refuses the ChatGPT token, so a title request
// there would never leave fx.
tmuxTest(
  "a Codex instance beside an AI Gateway first instance titles its session on Codex",
  async () => {
    const shown = await showInstanceBesideFirst("gateway", { gateway: [], codex: ["CODEX_INSTANCE_REPLY"] });

    await shown.fx.sendText("Name this chat on Codex.");
    await shown.fx.waitForReplyAndTurnEnd("CODEX_INSTANCE_REPLY", TIMEOUT);
    await waitForTrace(shown.tracePath, "event=title_generation_done");

    const titles = shown.codexRequests().filter((request) => request.body.includes(TITLE_GENERATION_MARKER));
    expect(titles.map((request) => (JSON.parse(request.body) as { model: string }).model)).toEqual(["gpt-5.6-luna"]);
    expect(titles.map((request) => request.authorization)).toEqual([`Bearer ${shown.codex.accessToken}`]);
    expect(shown.gatewayTurns()).toHaveLength(0);
    expect(shown.gatewayTitles()).toHaveLength(0);
    expect(shown.gatewaySaw(shown.codex.accessToken)).toEqual([]);
    expect(readFileSync(shown.tracePath, "utf8")).not.toContain("SubscriptionCredentialCannotAuthorizeGateway");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  90_000,
);

// In auto mode the instance's safety review never uses the first instance's
// reviewer, AI Gateway's, which would get the ChatGPT token (RULES S3).
tmuxTest(
  "a Codex instance beside an AI Gateway first instance reviews on Codex and never sends AI Gateway its ChatGPT token",
  async () => {
    const shown = await showInstanceBesideFirst(
      "gateway",
      { gateway: [], codex: [{ shell: "printf reviewed > instance-review.txt" }, "CODEX_INSTANCE_REPLY"] },
      true,
    );

    await shown.fx.sendText("Update instance-review.txt on Codex.");
    await shown.fx.waitForPane(
      (pane) => pane.includes("CODEX_INSTANCE_REPLY") || pane.includes("Safety review unavailable"),
      TIMEOUT,
    );
    await shown.fx.waitForReplyAndTurnEnd("CODEX_INSTANCE_REPLY", TIMEOUT);

    expect(shown.gatewaySaw(shown.codex.accessToken)).toEqual([]);
    expect(gateway!.classifierRequests).toHaveLength(0);
    const reviews = shown.codexRequests().filter((request) => request.body.includes('"name":"permission_decision"'));
    expect(reviews.map((request) => (JSON.parse(request.body) as { model: string }).model)).toEqual(["gpt-5.6-luna"]);
    expect(reviews.map((request) => request.authorization)).toEqual([`Bearer ${shown.codex.accessToken}`]);
    expect(readFileSync(join(shown.workspace, "instance-review.txt"), "utf8")).toBe("reviewed");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  90_000,
);

// The reverse; Codex's reviewer refuses the AI Gateway key, so the review
// would be unavailable and fx would ask the person.
tmuxTest(
  "an AI Gateway instance beside a Codex first instance reviews on AI Gateway and never sends Codex its AI Gateway key",
  async () => {
    const shown = await showInstanceBesideFirst(
      "codex",
      {
        gateway: [
          fakeGatewayToolCall("instance-shell", "shell", {
            request: { yield_time_ms: 30_000, action: "run", command: "printf reviewed > instance-review.txt" },
          }),
          fakeGatewayFinalText("GATEWAY_INSTANCE_REPLY"),
        ],
        codex: [],
      },
      true,
    );

    await shown.fx.sendText("Update instance-review.txt on AI Gateway.");
    await shown.fx.waitForPane(
      (pane) => pane.includes("GATEWAY_INSTANCE_REPLY") || pane.includes("Safety review unavailable"),
      TIMEOUT,
    );
    expect(await shown.fx.capturePane()).not.toContain("Safety review unavailable");
    await shown.fx.waitForReplyAndTurnEnd("GATEWAY_INSTANCE_REPLY", TIMEOUT);

    expect(codexSawSecret(shown.codexRequests(), ENV_TOKEN)).toBe(0);
    expect(gateway!.classifierRequests.map((request) => request.headers.get("authorization"))).toEqual([`Bearer ${ENV_TOKEN}`]);
    expect(shown.codexRequests().filter((request) => request.body.includes('"name":"permission_decision"'))).toHaveLength(0);
    expect(readFileSync(join(shown.workspace, "instance-review.txt"), "utf8")).toBe("reviewed");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  90_000,
);

test.skipIf(process.platform !== "darwin" || !tmuxAvailable())(
  "macOS TUI launch with provider google defers Keychain credential reads until after bootstrap",
  async () => {
    home = mkdtempSync(join(tmpdir(), "fx-macos-google-defer-"));
    stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ experimental: { google: true }, provider: "google" }) + "\n",
      { mode: 0o600 },
    );
    gateway = startFakeGateway([]);
    // Isolated USER keeps Keychain lookups off the host user's real items.
    const isolatedUser = `fx-e2e-p1-google-${process.pid}-${Date.now()}`;
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        USER: isolatedUser,
        FX_PROVIDER: "google",
        FX_DISABLE_KEYCHAIN: undefined,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        GEMINI_API_KEY: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TRACE_LOG: tracePath,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
      },
      stderrPath,
      width: 110,
      height: 30,
    });

    await session.waitForComposer(TIMEOUT);
    const deadline = Date.now() + TIMEOUT;
    let trace = "";
    while (Date.now() < deadline) {
      trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
      if (trace.includes("startup credential settled")) break;
      await Bun.sleep(50);
    }
    expect(trace).toContain("startup credential settled");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const LOGOUT_MATRIX_SEED = 20261227;
const LOGOUT_MATRIX_ITERATIONS = 18;
const LOGOUT_MATRIX_TOP_SOURCES = [
  undefined,
  "fx_login",
  "fx_login",
  "stored_key",
  "ai_gateway_api_key",
  "vercel_oidc_token",
  "gemini_api_key",
  "google_subscription",
  "chatgpt_subscription",
  "grok_subscription",
] as const;
const LOGOUT_MATRIX_WORKSPACE_SOURCES = [
  undefined,
  "fx_login",
  "stored_key",
  "gemini_api_key",
  "ai_gateway_api_key",
] as const;
const LOGOUT_MATRIX_SIBLING_SOURCES = [
  undefined,
  "fx_login",
  "stored_key",
  "vercel_oidc_token",
] as const;
const DROPPED_UNSTARTED_PROMPT_NOTICE = "Your last prompt had not started, so it was not sent.";
const DROPPED_TWO_UNSTARTED_PROMPTS_NOTICE = "Your last 2 prompts had not started, so they were not sent.";
const TINY_RED_PNG_BASE64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC";
const TINY_BLUE_PNG_BASE64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC";

function makeSeededPrng(seed: number): () => number {
  let state = seed >>> 0 || 1;
  return () => {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    return state >>> 0;
  };
}

function ensurePrivateDir(dir: string): void {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
}

function writePrivateFile(filePath: string, content: string | Uint8Array): void {
  writeFileSync(filePath, content, { mode: 0o600 });
  chmodSync(filePath, 0o600);
}

function writePrivateSettings(testHome: string, settings: Record<string, unknown>): string {
  const fxDir = join(testHome, ".fx");
  ensurePrivateDir(fxDir);
  const settingsPath = join(fxDir, "settings.json");
  const raw = JSON.stringify(settings) + "\n";
  writePrivateFile(settingsPath, raw);
  return raw;
}

function writePrivateStoredApiKey(testHome: string, token = STORED_TOKEN): void {
  const fxDir = join(testHome, ".fx");
  ensurePrivateDir(fxDir);
  writePrivateFile(join(fxDir, "api-key"), `${token}\n`);
}

function createCaseDirs(root: string, label: string): {
  caseHome: string;
  wsReal: string;
  otherReal: string;
  tracePath: string;
} {
  const base = join(root, label);
  const caseHome = join(base, "home");
  const ws = join(base, "ws");
  const other = join(base, "other");
  mkdirSync(caseHome, { recursive: true, mode: 0o700 });
  chmodSync(caseHome, 0o700);
  mkdirSync(ws, { recursive: true, mode: 0o755 });
  mkdirSync(other, { recursive: true, mode: 0o755 });
  return {
    caseHome,
    wsReal: realpathSync(ws),
    otherReal: realpathSync(other),
    tracePath: join(base, "trace.log"),
  };
}

function isolatedLogoutCliEnv(
  testHome: string,
  issuerUrl: string,
  tracePath: string,
): Record<string, string | undefined> {
  return {
    ...logoutEnv(testHome, issuerUrl, tracePath),
    FX_HOME: undefined,
    FX_NO_OPEN_BROWSER: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    GEMINI_API_KEY: undefined,
  };
}

type SavedSettingsObject = {
  credential_source?: unknown;
  theme?: unknown;
  workspaces?: Record<string, Record<string, unknown>>;
  [key: string]: unknown;
};

function expectWorkspaceEntryState(
  workspaces: Record<string, Record<string, unknown>> | undefined,
  key: string,
  initialEntry: Record<string, unknown> | undefined,
  expectCleared: boolean,
  context: string,
): void {
  const actual = workspaces?.[key];
  if (initialEntry === undefined) {
    expect(actual, `${context}: unexpected workspace entry ${key}`).toBeUndefined();
    return;
  }
  if (!expectCleared) {
    expect(actual, `${context}: workspace entry ${key} changed`).toEqual(initialEntry);
    return;
  }
  const { credential_source: _removed, ...rest } = initialEntry;
  if (Object.keys(rest).length === 0) {
    expect(actual?.credential_source, `${context}: ${key}.credential_source remained`).toBeUndefined();
    expect(actual ?? {}, `${context}: ${key} retained unexpected fields`).toEqual({});
    return;
  }
  expect(actual, `${context}: ${key} did not match expected fields`).toEqual(rest);
}

function seedExpiredTwoTeamLogin(testHome: string, issuerUrl: string): void {
  signInKeyedFxLogin(testHome, {
    issuer: issuerUrl,
    client_id: "test-client",
    access_token: LOGIN_TOKEN,
    refresh_token: "seeded-refresh-token",
    expires_at_ms: Date.now() - 60_000,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    account_id: "acct_alpha",
    team_id: "team_alpha",
    team_slug: "alpha-team",
  });
}

async function signInAndSelectBetaTeam(target: TmuxSession): Promise<void> {
  await target.sendText("/login");
  await target.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
  await target.sendKeys("Enter");
  await target.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
  await target.sendKeys("Enter");
  await target.waitForPane(
    (pane) =>
      (pane.includes("alpha-team") || pane.includes("Alpha Team")) &&
      (pane.includes("beta-team") || pane.includes("Beta Team")),
    TIMEOUT,
  );
  await target.sendKeys("Down");
  await target.sendKeys("Enter");
  await target.waitForText("Changed Vercel team to Beta Team (beta-team).", TIMEOUT);
}

const PARKED_PROMPT_TEAMS = [
  { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" },
  { id: "team_beta", slug: "beta-team", name: "Beta Team" },
];

const PARKED_PROMPT_VISION_MODELS = [
  {
    id: FAKE_GATEWAY_MODEL,
    type: "language" as const,
    tags: ["vision", "file-input", "tool-use"],
    context_window: 1_000_000,
  },
];

const BRACKETED_PASTE_START = ["1b", "5b", "32", "30", "30", "7e"] as const;
const BRACKETED_PASTE_END = ["1b", "5b", "32", "30", "31", "7e"] as const;
const GATEWAY_IMAGE_LOCATION_NOTES = /^(\[Image #\d+ \(image\/[a-z]+\) [^\n]*\]\n)+/;

type GatewayUserMessagePart = {
  type: string;
  text?: string;
  mediaType?: string;
  data?: { type?: string; data?: string };
};

function parkedPromptEnv(): Record<string, string | undefined> {
  return {
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    GEMINI_API_KEY: undefined,
    FX_HOME: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_SOUND: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_TRACE_SCOPES: "auth,input,prompt",
  };
}

function writePrivatePngFixture(filePath: string, base64: string): Buffer {
  const bytes = Buffer.from(base64, "base64");
  writePrivateFile(filePath, bytes);
  return bytes;
}

async function pasteBracketedText(target: TmuxSession, text: string): Promise<void> {
  const payload = Array.from(new TextEncoder().encode(text), (byte) => byte.toString(16).padStart(2, "0"));
  await target.sendHexBytes([...BRACKETED_PASTE_START, ...payload, ...BRACKETED_PASTE_END]);
}

function composerBlockLines(pane: string): string[] {
  const rows = pane.split("\n").map((line) => line.trimEnd());
  let end = rows.length - 1;
  while (end >= 0 && !rows[end]!.startsWith("┃")) end -= 1;
  if (end < 0) return [];
  let start = end;
  while (start > 0 && rows[start - 1]!.startsWith("┃")) start -= 1;
  return rows.slice(start, end + 1);
}

function composerText(pane: string): string {
  return composerBlockLines(pane)
    .map((line) => (line.startsWith("┃ ") ? line.slice(2) : line.slice(1)))
    .join("\n");
}

async function clearComposerWithDoubleEscape(target: TmuxSession): Promise<void> {
  await target.sendKeys("Escape");
  await target.waitForPane((pane) => pane.includes("esc again to clear"), TIMEOUT);
  await target.sendKeys("Escape");
  await target.waitForPane(
    (pane) => composerText(pane) === "" && !pane.includes("esc again to clear"),
    TIMEOUT,
  );
}

async function attachImageAndSendPrompt(
  target: TmuxSession,
  imagePath: string,
  expectedChip: string,
  promptText: string,
): Promise<void> {
  await pasteBracketedText(target, imagePath);
  await target.waitForPane((pane) => composerText(pane).includes(expectedChip), TIMEOUT);
  await target.sendLiteralText(` ${promptText}`);
  await target.waitForPane((pane) => composerText(pane) === `${expectedChip} ${promptText}`, TIMEOUT);
  await target.sendKeys("Enter");
}

function parseRestoredImageChip(line: string, expectedPrompt: string, context: string): number {
  const match = /^\[Image (\d+)\] (.*)$/.exec(line);
  expect(match, `${context}: expected live image chip in composer line ${JSON.stringify(line)}`).not.toBeNull();
  const imageId = Number(match![1]);
  expect(imageId, `${context}: expected positive restored image id`).toBeGreaterThanOrEqual(1);
  expect(match![2], `${context}: expected restored prompt text`).toBe(expectedPrompt);
  return imageId;
}

function gatewayUserMessageParts(rawBody: string): GatewayUserMessagePart[] {
  const parsed = JSON.parse(rawBody) as {
    prompt: Array<{ role: string; content: GatewayUserMessagePart[] }>;
  };
  return parsed.prompt.findLast((entry) => entry.role === "user")?.content ?? [];
}

describe("logout saved credential selection and parked prompt dismissal", () => {
  test(
    "fx logout clears matching workspace fx_login including trailing-slash duplicate while preserving top-level source",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-logout-ws-dual-"));
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
      const { caseHome, wsReal, otherReal, tracePath } = createCaseDirs(home, "dual");
      const wsSlash = `${wsReal}/`;
      writeKeyedSeededFxLogin(caseHome, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
      writePrivateStoredApiKey(caseHome);
      writePrivateSettings(caseHome, {
        credential_source: "stored_key",
        theme: "dark",
        workspaces: {
          [wsReal]: { credential_source: "fx_login", theme: "light" },
          [wsSlash]: { credential_source: "fx_login" },
          [otherReal]: { credential_source: "fx_login", theme: "dark" },
        },
      });

      const result = await runFx(["logout"], {
        cwd: wsReal,
        env: isolatedLogoutCliEnv(caseHome, oauth.issuerUrl, tracePath),
        timeoutMs: TIMEOUT,
      });
      const ctx = `trace=${tracePath} stdout=${JSON.stringify(result.stdout)} stderr=${JSON.stringify(result.stderr)}`;
      expect(result.code, ctx).toBe(0);
      expect(result.stdout, ctx).toBe("Signed out of fx.\n");
      expect(result.stderr, ctx).toBe("");
      expect(anyFxLoginStored(caseHome), ctx).toBe(false);

      const after = JSON.parse(readFileSync(join(caseHome, ".fx", "settings.json"), "utf8")) as SavedSettingsObject;
      expect(after.credential_source, ctx).toBe("stored_key");
      expect(after.theme, ctx).toBe("dark");
      expectWorkspaceEntryState(after.workspaces, wsReal, { credential_source: "fx_login", theme: "light" }, true, ctx);
      expectWorkspaceEntryState(after.workspaces, wsSlash, { credential_source: "fx_login" }, true, ctx);
      expectWorkspaceEntryState(after.workspaces, otherReal, { credential_source: "fx_login", theme: "dark" }, false, ctx);
    },
    TIMEOUT,
  );

  test(
    "fx logout clears dangling fx_login pins when no login session exists",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-logout-dangling-"));
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);

      const both = createCaseDirs(home, "both");
      const bothSlash = `${both.wsReal}/`;
      writePrivateSettings(both.caseHome, {
        credential_source: "fx_login",
        theme: "dark",
        workspaces: {
          [both.wsReal]: { credential_source: "fx_login" },
          [bothSlash]: { credential_source: "fx_login", theme: "light" },
          [both.otherReal]: { credential_source: "fx_login" },
        },
      });
      const bothRes = await runFx(["logout"], {
        cwd: both.wsReal,
        env: isolatedLogoutCliEnv(both.caseHome, oauth.issuerUrl, both.tracePath),
        timeoutMs: TIMEOUT,
      });
      const bothCtx = `both trace=${both.tracePath} stderr=${JSON.stringify(bothRes.stderr)}`;
      expect(bothRes.code, bothCtx).toBe(0);
      expect(bothRes.stdout, bothCtx).toBe("No fx login session found.\n");
      expect(bothRes.stderr, bothCtx).toBe("");
      const bothAfter = JSON.parse(readFileSync(join(both.caseHome, ".fx", "settings.json"), "utf8")) as SavedSettingsObject;
      expect(bothAfter.credential_source, bothCtx).toBeUndefined();
      expect(bothAfter.theme, bothCtx).toBe("dark");
      expectWorkspaceEntryState(bothAfter.workspaces, both.wsReal, { credential_source: "fx_login" }, true, bothCtx);
      expectWorkspaceEntryState(bothAfter.workspaces, bothSlash, { credential_source: "fx_login", theme: "light" }, true, bothCtx);
      expectWorkspaceEntryState(bothAfter.workspaces, both.otherReal, { credential_source: "fx_login" }, false, bothCtx);

      const wsOnly = createCaseDirs(home, "ws-only");
      writePrivateSettings(wsOnly.caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [wsOnly.wsReal]: { credential_source: "fx_login" },
          [wsOnly.otherReal]: { credential_source: "stored_key" },
        },
      });
      const wsRes = await runFx(["logout"], {
        cwd: wsOnly.wsReal,
        env: isolatedLogoutCliEnv(wsOnly.caseHome, oauth.issuerUrl, wsOnly.tracePath),
        timeoutMs: TIMEOUT,
      });
      const wsCtx = `ws-only trace=${wsOnly.tracePath} stderr=${JSON.stringify(wsRes.stderr)}`;
      expect(wsRes.code, wsCtx).toBe(0);
      expect(wsRes.stdout, wsCtx).toBe("No fx login session found.\n");
      expect(wsRes.stderr, wsCtx).toBe("");
      const wsAfter = JSON.parse(readFileSync(join(wsOnly.caseHome, ".fx", "settings.json"), "utf8")) as SavedSettingsObject;
      expect(wsAfter.credential_source, wsCtx).toBe("stored_key");
      expectWorkspaceEntryState(wsAfter.workspaces, wsOnly.wsReal, { credential_source: "fx_login" }, true, wsCtx);
      expectWorkspaceEntryState(wsAfter.workspaces, wsOnly.otherReal, { credential_source: "stored_key" }, false, wsCtx);
    },
    TIMEOUT,
  );

  test(
    "fx logout skips settings.lock and profile creation when nothing matches and ignores corrupt settings.json",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-logout-noop-corrupt-"));
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);

      const empty = createCaseDirs(home, "empty");
      const emptyRes = await runFx(["logout"], {
        cwd: empty.wsReal,
        env: isolatedLogoutCliEnv(empty.caseHome, oauth.issuerUrl, empty.tracePath),
        timeoutMs: TIMEOUT,
      });
      expect(emptyRes.code, `empty trace=${empty.tracePath}`).toBe(0);
      expect(emptyRes.stdout).toBe("No fx login session found.\n");
      expect(existsSync(join(empty.caseHome, ".fx"))).toBe(false);

      const withSession = createCaseDirs(home, "with-session");
      writeKeyedSeededFxLogin(withSession.caseHome, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
      const rawWithSession = writePrivateSettings(withSession.caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [withSession.wsReal]: { credential_source: "stored_key" },
          [withSession.otherReal]: { credential_source: "fx_login" },
        },
      });
      const sessRes = await runFx(["logout"], {
        cwd: withSession.wsReal,
        env: isolatedLogoutCliEnv(withSession.caseHome, oauth.issuerUrl, withSession.tracePath),
        timeoutMs: TIMEOUT,
      });
      const sessCtx = `with-session trace=${withSession.tracePath} stderr=${JSON.stringify(sessRes.stderr)}`;
      expect(sessRes.code, sessCtx).toBe(0);
      expect(sessRes.stdout, sessCtx).toBe("Signed out of fx.\n");
      expect(anyFxLoginStored(withSession.caseHome), sessCtx).toBe(false);
      expect(readFileSync(join(withSession.caseHome, ".fx", "settings.json"), "utf8"), sessCtx).toBe(rawWithSession);
      expect(existsSync(join(withSession.caseHome, ".fx", "settings.lock")), sessCtx).toBe(false);

      const noSession = createCaseDirs(home, "no-session");
      const rawNoSession = writePrivateSettings(noSession.caseHome, {
        credential_source: "gemini_api_key",
        workspaces: { [noSession.otherReal]: { credential_source: "fx_login" } },
      });
      const noSessRes = await runFx(["logout"], {
        cwd: noSession.wsReal,
        env: isolatedLogoutCliEnv(noSession.caseHome, oauth.issuerUrl, noSession.tracePath),
        timeoutMs: TIMEOUT,
      });
      const noSessCtx = `no-session trace=${noSession.tracePath} stderr=${JSON.stringify(noSessRes.stderr)}`;
      expect(noSessRes.code, noSessCtx).toBe(0);
      expect(noSessRes.stdout, noSessCtx).toBe("No fx login session found.\n");
      expect(readFileSync(join(noSession.caseHome, ".fx", "settings.json"), "utf8"), noSessCtx).toBe(rawNoSession);
      expect(existsSync(join(noSession.caseHome, ".fx", "settings.lock")), noSessCtx).toBe(false);

      for (const hasSession of [true, false]) {
        const corrupt = createCaseDirs(home, hasSession ? "corrupt-session" : "corrupt-empty");
        const fxDir = join(corrupt.caseHome, ".fx");
        ensurePrivateDir(fxDir);
        const corruptBody = "{not valid json\n";
        const settingsPath = join(fxDir, "settings.json");
        writePrivateFile(settingsPath, corruptBody);
        if (hasSession) {
          writeKeyedSeededFxLogin(corrupt.caseHome, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
        }
        const corruptRes = await runFx(["logout"], {
          cwd: corrupt.wsReal,
          env: isolatedLogoutCliEnv(corrupt.caseHome, oauth.issuerUrl, corrupt.tracePath),
          timeoutMs: TIMEOUT,
        });
        const ctx = `corrupt hasSession=${hasSession} trace=${corrupt.tracePath} stderr=${JSON.stringify(corruptRes.stderr)}`;
        expect(corruptRes.code, ctx).toBe(0);
        expect(corruptRes.stdout, ctx).toBe(hasSession ? "Signed out of fx.\n" : "No fx login session found.\n");
        expect(corruptRes.stderr, ctx).toBe("");
        expect(anyFxLoginStored(corrupt.caseHome), ctx).toBe(false);
        expect(readFileSync(settingsPath, "utf8"), ctx).toBe(corruptBody);
        expect(existsSync(join(fxDir, "settings.lock")), ctx).toBe(false);
        expect(readdirSync(fxDir).some((name) => name.includes(".corrupt")), ctx).toBe(false);
      }
    },
    TIMEOUT,
  );

  test(
    "fx logout preserves unrelated sources across a seeded matrix of workspace and session states",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-logout-seeded-matrix-"));
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN);
      const next = makeSeededPrng(LOGOUT_MATRIX_SEED);

      for (let index = 0; index < LOGOUT_MATRIX_ITERATIONS; index += 1) {
        const topSource = LOGOUT_MATRIX_TOP_SOURCES[next() % LOGOUT_MATRIX_TOP_SOURCES.length];
        const cwdSource = LOGOUT_MATRIX_WORKSPACE_SOURCES[next() % LOGOUT_MATRIX_WORKSPACE_SOURCES.length];
        const cwdSlashSource = LOGOUT_MATRIX_WORKSPACE_SOURCES[next() % LOGOUT_MATRIX_WORKSPACE_SOURCES.length];
        const siblingSource = LOGOUT_MATRIX_SIBLING_SOURCES[next() % LOGOUT_MATRIX_SIBLING_SOURCES.length];
        const hasSession = (next() & 1) === 1;
        const useVercelArg = (next() & 1) === 1;
        const keepExtraFields = (next() & 1) === 1;

        const { caseHome, wsReal, otherReal, tracePath } = createCaseDirs(home, `iter-${index}`);
        const wsSlash = `${wsReal}/`;
        if (hasSession) {
          writeKeyedSeededFxLogin(caseHome, Date.now() + 60 * 60 * 1000, oauth.issuerUrl, "team_123");
        }

        const initial: SavedSettingsObject = {};
        if (topSource !== undefined) initial.credential_source = topSource;
        if (keepExtraFields) initial.theme = "dark";
        const workspaces: Record<string, Record<string, unknown>> = {};
        if (cwdSource !== undefined || keepExtraFields) {
          const entry: Record<string, unknown> = {};
          if (cwdSource !== undefined) entry.credential_source = cwdSource;
          if (keepExtraFields) entry.theme = "light";
          workspaces[wsReal] = entry;
        }
        if (cwdSlashSource !== undefined) {
          workspaces[wsSlash] = { credential_source: cwdSlashSource };
        }
        if (siblingSource !== undefined) {
          workspaces[otherReal] = { credential_source: siblingSource, ...(keepExtraFields ? { theme: "dark" } : {}) };
        }
        if (Object.keys(workspaces).length > 0) initial.workspaces = workspaces;

        const rawBefore = writePrivateSettings(caseHome, initial);
        const args = useVercelArg ? ["logout", "vercel"] : ["logout"];
        const result = await runFx(args, {
          cwd: wsReal,
          env: isolatedLogoutCliEnv(caseHome, oauth.issuerUrl, tracePath),
          timeoutMs: TIMEOUT,
        });
        const ctx = `seed=${LOGOUT_MATRIX_SEED} iter=${index} top=${String(topSource)} cwd=${String(cwdSource)} slash=${String(cwdSlashSource)} sibling=${String(siblingSource)} hasSession=${hasSession} args=${args.join(" ")} trace=${tracePath} stderr=${JSON.stringify(result.stderr)}`;

        expect(result.code, ctx).toBe(0);
        expect(result.stdout, ctx).toBe(hasSession ? "Signed out of fx.\n" : "No fx login session found.\n");
        expect(result.stderr, ctx).toBe("");
        expect(anyFxLoginStored(caseHome), ctx).toBe(false);

        const settingsPath = join(caseHome, ".fx", "settings.json");
        const lockPath = join(caseHome, ".fx", "settings.lock");
        const shouldChange = topSource === "fx_login" || cwdSource === "fx_login" || cwdSlashSource === "fx_login";
        if (!shouldChange) {
          expect(readFileSync(settingsPath, "utf8"), ctx).toBe(rawBefore);
          expect(existsSync(lockPath), ctx).toBe(false);
          continue;
        }

        const after = JSON.parse(readFileSync(settingsPath, "utf8")) as SavedSettingsObject;
        expect(after.credential_source, ctx).toBe(topSource === "fx_login" ? undefined : topSource);
        expect(after.theme, ctx).toBe(keepExtraFields ? "dark" : undefined);
        const allowedTopKeys = new Set(Object.keys(initial));
        if (topSource === "fx_login") allowedTopKeys.delete("credential_source");
        for (const key of Object.keys(after)) {
          expect(allowedTopKeys.has(key), `${ctx}: unexpected top-level key ${key}`).toBe(true);
        }
        const allowedWsKeys = new Set(Object.keys(workspaces));
        for (const key of Object.keys(after.workspaces ?? {})) {
          expect(allowedWsKeys.has(key), `${ctx}: unexpected workspace key ${key}`).toBe(true);
        }
        expectWorkspaceEntryState(after.workspaces, wsReal, workspaces[wsReal], cwdSource === "fx_login", ctx);
        expectWorkspaceEntryState(after.workspaces, wsSlash, workspaces[wsSlash], cwdSlashSource === "fx_login", ctx);
        expectWorkspaceEntryState(after.workspaces, otherReal, workspaces[otherReal], false, ctx);
      }
    },
    60_000,
  );

  tmuxTest(
    "direct Escape on an empty draft restores a parked prompt with its image and does not replay it on next sign-in",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-esc-parked-prompt-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, tracePath } = createCaseDirs(home, "run");
      const imagePath = join(home, "parked-escape.png");
      writePrivatePngFixture(imagePath, TINY_RED_PNG_BASE64);
      const parkedPrompt = "PARKED_PROMPT_FOR_DIRECT_ESCAPE";
      const freshPrompt = "FRESH_PROMPT_AFTER_DIRECT_ESCAPE";
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway(
        (body) =>
          fakeGatewayFinalText(body.includes(parkedPrompt) ? "UNEXPECTED_PARKED_REPLY" : "FRESH_AFTER_ESCAPE_REPLY"),
        { models: PARKED_PROMPT_VISION_MODELS },
      );
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await attachImageAndSendPrompt(session, imagePath, "[Image 1]", parkedPrompt);
      const parkedPane = await session.waitForPane(
        (pane) => pane.includes("Your prompt is saved.") && turnSettled(pane),
        TIMEOUT,
      );
      expect(composerText(parkedPane), ctx).toBe("");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendKeys("Escape");
      const afterEscapePane = await session.waitForPane(
        (pane) =>
          collapsedText(pane).includes(DROPPED_UNSTARTED_PROMPT_NOTICE) &&
          composerText(pane).includes(parkedPrompt),
        TIMEOUT,
      );
      parseRestoredImageChip(composerText(afterEscapePane), parkedPrompt, ctx);
      expect(gateway.requests, ctx).toHaveLength(0);

      await clearComposerWithDoubleEscape(session);
      await signInAndSelectBetaTeam(session);
      expect(savedTeamId(caseHome), ctx).toBe("team_beta");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendText(freshPrompt);
      await session.waitForReplyAndTurnEnd("FRESH_AFTER_ESCAPE_REPLY", TIMEOUT);
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(gateway.requests[0]!.body, ctx).toContain(freshPrompt);
      expect(gateway.requests[0]!.body, ctx).not.toContain(parkedPrompt);
      expect(gatewayUserMessageParts(gateway.requests[0]!.body).filter((part) => part.type === "file"), ctx).toHaveLength(
        0,
      );
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );

  tmuxTest(
    "/logout while a prompt awaits sign-in restores the parked prompt with its image and clears only the workspace fx_login pin",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-logout-parked-prompt-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, otherReal, tracePath } = createCaseDirs(home, "run");
      const imagePath = join(home, "parked-logout.png");
      writePrivatePngFixture(imagePath, TINY_RED_PNG_BASE64);
      const parkedPrompt = "PARKED_PROMPT_FOR_LOGOUT";
      const freshPrompt = "FRESH_PROMPT_AFTER_LOGOUT";
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway(
        (body) =>
          fakeGatewayFinalText(body.includes(parkedPrompt) ? "UNEXPECTED_PARKED_REPLY" : "FRESH_AFTER_LOGOUT_REPLY"),
        { models: PARKED_PROMPT_VISION_MODELS },
      );
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);
      writePrivateStoredApiKey(caseHome);
      writePrivateSettings(caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [wsReal]: { credential_source: "fx_login", theme: "light" },
          [otherReal]: { credential_source: "fx_login" },
        },
      });

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await attachImageAndSendPrompt(session, imagePath, "[Image 1]", parkedPrompt);
      const parkedPane = await session.waitForPane(
        (pane) => pane.includes("Your prompt is saved.") && turnSettled(pane),
        TIMEOUT,
      );
      expect(composerText(parkedPane), ctx).toBe("");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendText("/logout");
      await session.waitForPane(
        (pane) => pane.includes("No fx login session found.") || pane.includes("Signed out of fx."),
        TIMEOUT,
      );
      const scrollback = collapsedText(await session.captureFullScrollback());
      expect(scrollback, ctx).toContain(DROPPED_UNSTARTED_PROMPT_NOTICE);
      const restoredPane = await session.waitForPane((pane) => composerText(pane).includes(parkedPrompt), TIMEOUT);
      parseRestoredImageChip(composerText(restoredPane), parkedPrompt, ctx);

      const afterLogout = JSON.parse(
        readFileSync(join(caseHome, ".fx", "settings.json"), "utf8"),
      ) as SavedSettingsObject;
      expect(afterLogout.credential_source, ctx).toBe("stored_key");
      expectWorkspaceEntryState(
        afterLogout.workspaces,
        wsReal,
        { credential_source: "fx_login", theme: "light" },
        true,
        ctx,
      );
      expectWorkspaceEntryState(
        afterLogout.workspaces,
        otherReal,
        { credential_source: "fx_login" },
        false,
        ctx,
      );
      expect(gateway.requests, ctx).toHaveLength(0);

      await clearComposerWithDoubleEscape(session);
      await signInAndSelectBetaTeam(session);
      expect(savedTeamId(caseHome), ctx).toBe("team_beta");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendText(freshPrompt);
      await session.waitForReplyAndTurnEnd("FRESH_AFTER_LOGOUT_REPLY", TIMEOUT);
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(gateway.requests[0]!.body, ctx).toContain(freshPrompt);
      expect(gateway.requests[0]!.body, ctx).not.toContain(parkedPrompt);
      expect(gatewayUserMessageParts(gateway.requests[0]!.body).filter((part) => part.type === "file"), ctx).toHaveLength(
        0,
      );
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );

  tmuxTest(
    "pressing Enter on a prompt restored by /logout sends its text and attached image",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-logout-resubmit-image-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, tracePath } = createCaseDirs(home, "run");
      const imagePath = join(home, "resubmit-source.png");
      const imageBytes = writePrivatePngFixture(imagePath, TINY_RED_PNG_BASE64);
      const parkedPrompt = "PARKED_IMAGE_PROMPT_FOR_RESUBMIT";
      const editSuffix = "RESUBMITTED";
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("RESTORED_LOGOUT_REPLY"), {
        models: PARKED_PROMPT_VISION_MODELS,
      });
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);
      writePrivateStoredApiKey(caseHome);
      writePrivateSettings(caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [wsReal]: { credential_source: "fx_login" },
        },
      });

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await attachImageAndSendPrompt(session, imagePath, "[Image 1]", parkedPrompt);
      const parkedPane = await session.waitForPane(
        (pane) => pane.includes("Your prompt is saved.") && turnSettled(pane),
        TIMEOUT,
      );
      expect(composerText(parkedPane), ctx).toBe("");
      expect(gateway.requests, ctx).toHaveLength(0);

      // Remove the source file before restore to confirm the restored attachment uses its own snapshot.
      unlinkSync(imagePath);

      await session.sendText("/logout");
      await session.waitForPane(
        (pane) => pane.includes("No fx login session found.") || pane.includes("Signed out of fx."),
        TIMEOUT,
      );
      const scrollback = collapsedText(await session.captureFullScrollback());
      expect(scrollback, ctx).toContain(DROPPED_UNSTARTED_PROMPT_NOTICE);
      const restoredPane = await session.waitForPane((pane) => composerText(pane).includes(parkedPrompt), TIMEOUT);
      const restoredId = parseRestoredImageChip(composerText(restoredPane), parkedPrompt, ctx);
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendLiteralText(` ${editSuffix}`);
      await session.waitForPane(
        (pane) => composerText(pane) === `[Image ${restoredId}] ${parkedPrompt} ${editSuffix}`,
        TIMEOUT,
      );
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("RESTORED_LOGOUT_REPLY", TIMEOUT);

      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${STORED_TOKEN}`);
      const parts = gatewayUserMessageParts(gateway.requests[0]!.body);
      const fileParts = parts.filter((part) => part.type === "file");
      expect(fileParts, ctx).toHaveLength(1);
      expect(fileParts[0]!.mediaType, ctx).toBe("image/png");
      expect(Buffer.from(fileParts[0]!.data?.data ?? "", "base64"), ctx).toEqual(imageBytes);
      const textPart = parts.find((part) => part.type === "text")?.text ?? "";
      expect(textPart, ctx).toContain(`[Image #${restoredId} (image/png)`);
      expect(textPart, ctx).not.toContain("not sent");
      expect(textPart, ctx).not.toContain(imagePath);
      expect(textPart.replace(GATEWAY_IMAGE_LOCATION_NOTES, ""), ctx).toBe(
        `[Image #${restoredId}] ${parkedPrompt} ${editSuffix}`,
      );

      await signInAndSelectBetaTeam(session);
      expect(savedTeamId(caseHome), ctx).toBe("team_beta");
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );

  tmuxTest(
    "/logout after a staged image keeps that image and appends the restored prompt and image with distinct ids",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-logout-staged-image-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, tracePath } = createCaseDirs(home, "run");
      const firstImagePath = join(home, "first-red.png");
      const secondImagePath = join(home, "second-blue.png");
      const firstImageBytes = writePrivatePngFixture(firstImagePath, TINY_RED_PNG_BASE64);
      const secondImageBytes = writePrivatePngFixture(secondImagePath, TINY_BLUE_PNG_BASE64);
      const parkedPrompt = "FIRST_PARKED_IMAGE_PROMPT";
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("RESTORED_BOTH_IMAGES_REPLY"), {
        models: PARKED_PROMPT_VISION_MODELS,
      });
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);
      writePrivateStoredApiKey(caseHome);
      writePrivateSettings(caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [wsReal]: { credential_source: "fx_login" },
        },
      });

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await attachImageAndSendPrompt(session, firstImagePath, "[Image 1]", parkedPrompt);
      const parkedPane = await session.waitForPane(
        (pane) => pane.includes("Your prompt is saved.") && turnSettled(pane),
        TIMEOUT,
      );
      expect(composerText(parkedPane), ctx).toBe("");
      expect(gateway.requests, ctx).toHaveLength(0);

      await pasteBracketedText(session, secondImagePath);
      await session.waitForPane((pane) => composerText(pane) === "[Image 2]", TIMEOUT);
      await session.sendLiteralText(" /logout");
      await session.waitForPane((pane) => composerText(pane) === "[Image 2] /logout", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => pane.includes("No fx login session found.") || pane.includes("Signed out of fx."),
        TIMEOUT,
      );
      const scrollback = collapsedText(await session.captureFullScrollback());
      expect(scrollback, ctx).toContain(DROPPED_UNSTARTED_PROMPT_NOTICE);
      const restoredPane = await session.waitForPane((pane) => composerText(pane).includes(parkedPrompt), TIMEOUT);
      const restoredLines = composerText(restoredPane).split("\n");
      expect(restoredLines, `${ctx}: composer=${JSON.stringify(composerText(restoredPane))}`).toHaveLength(3);
      expect(restoredLines[0], ctx).toBe("[Image 2]");
      expect(restoredLines[1], ctx).toBe("");
      const restoredId = parseRestoredImageChip(restoredLines[2]!, parkedPrompt, ctx);
      expect(restoredId, ctx).not.toBe(2);
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("RESTORED_BOTH_IMAGES_REPLY", TIMEOUT);
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${STORED_TOKEN}`);
      const parts = gatewayUserMessageParts(gateway.requests[0]!.body);
      const fileParts = parts.filter((part) => part.type === "file");
      expect(fileParts, ctx).toHaveLength(2);
      expect(fileParts[0]!.mediaType, ctx).toBe("image/png");
      expect(fileParts[1]!.mediaType, ctx).toBe("image/png");
      expect(Buffer.from(fileParts[0]!.data?.data ?? "", "base64"), ctx).toEqual(secondImageBytes);
      expect(Buffer.from(fileParts[1]!.data?.data ?? "", "base64"), ctx).toEqual(firstImageBytes);
      const textPart = parts.find((part) => part.type === "text")?.text ?? "";
      expect(textPart, ctx).toContain("[Image #2 (image/png)");
      expect(textPart, ctx).toContain(`[Image #${restoredId} (image/png)`);
      expect(textPart, ctx).not.toContain("not sent");
      expect(textPart, ctx).not.toContain(firstImagePath);
      expect(textPart, ctx).not.toContain(secondImagePath);
      expect(textPart.replace(GATEWAY_IMAGE_LOCATION_NOTES, ""), ctx).toMatch(
        new RegExp(`^\\[Image #2\\] ?\\n\\n\\[Image #${restoredId}\\] ${parkedPrompt}$`),
      );

      await signInAndSelectBetaTeam(session);
      expect(savedTeamId(caseHome), ctx).toBe("team_beta");
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );

  tmuxTest(
    "Escape clears a typed draft first, then restores two parked prompts separated by a blank line",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-esc-draft-and-held-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, tracePath } = createCaseDirs(home, "run");
      const firstPrompt = "FIRST_PARKED_FOR_ESCAPE";
      const secondPrompt = "SECOND_HELD_FOR_ESCAPE";
      const typedDraft = "DRAFT_KEEP";
      const freshPrompt = "FRESH_PROMPT_AFTER_HELD_ESCAPE";
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway((body) =>
        fakeGatewayFinalText(
          body.includes(firstPrompt) || body.includes(secondPrompt)
            ? "UNEXPECTED_PARKED_REPLY"
            : "FRESH_AFTER_HELD_ESCAPE_REPLY",
        ),
      );
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await session.sendText(firstPrompt);
      await session.waitForPane((pane) => pane.includes("Your prompt is saved.") && turnSettled(pane), TIMEOUT);
      await session.sendText(secondPrompt);
      await session.waitForText(`┋ ${secondPrompt}`, TIMEOUT);

      await session.sendLiteralText(typedDraft);
      await session.waitForPane((pane) => composerText(pane) === typedDraft, TIMEOUT);

      await session.sendKeys("Escape");
      const armedPane = await session.waitForPane((pane) => pane.includes("esc again to clear"), TIMEOUT);
      expect(composerText(armedPane), ctx).toBe(typedDraft);
      expect(armedPane, ctx).toContain(`┋ ${secondPrompt}`);
      expect(collapsedText(await session.captureFullScrollback()), ctx).not.toContain("had not started, so");

      await session.sendKeys("Escape");
      const clearedPane = await session.waitForPane(
        (pane) => composerText(pane) === "" && !pane.includes("esc again to clear"),
        TIMEOUT,
      );
      expect(clearedPane, ctx).toContain(`┋ ${secondPrompt}`);
      expect(collapsedText(await session.captureFullScrollback()), ctx).not.toContain("had not started, so");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendKeys("Escape");
      const restoredPane = await session.waitForPane(
        (pane) =>
          collapsedText(pane).includes(DROPPED_TWO_UNSTARTED_PROMPTS_NOTICE) &&
          composerText(pane).includes(secondPrompt),
        TIMEOUT,
      );
      expect(composerText(restoredPane), ctx).toBe(`${firstPrompt}\n\n${secondPrompt}`);
      expect(restoredPane, ctx).not.toContain(`┋ ${secondPrompt}`);
      expect(gateway.requests, ctx).toHaveLength(0);

      await clearComposerWithDoubleEscape(session);
      await signInAndSelectBetaTeam(session);
      expect(savedTeamId(caseHome), ctx).toBe("team_beta");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendText(freshPrompt);
      await session.waitForReplyAndTurnEnd("FRESH_AFTER_HELD_ESCAPE_REPLY", TIMEOUT);
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(gateway.requests[0]!.body, ctx).toContain(freshPrompt);
      expect(gateway.requests[0]!.body, ctx).not.toContain(firstPrompt);
      expect(gateway.requests[0]!.body, ctx).not.toContain(secondPrompt);
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );

  tmuxTest(
    "/logout restores two parked prompts in order separated by a blank line",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-logout-two-parked-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, tracePath } = createCaseDirs(home, "run");
      const firstPrompt = "FIRST_PARKED_FOR_LOGOUT";
      const secondPrompt = "SECOND_HELD_FOR_LOGOUT";
      const freshPrompt = "FRESH_PROMPT_AFTER_HELD_LOGOUT";
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway((body) =>
        fakeGatewayFinalText(
          body.includes(firstPrompt) || body.includes(secondPrompt)
            ? "UNEXPECTED_PARKED_REPLY"
            : "FRESH_AFTER_HELD_LOGOUT_REPLY",
        ),
      );
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);
      writePrivateStoredApiKey(caseHome);
      writePrivateSettings(caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [wsReal]: { credential_source: "fx_login" },
        },
      });

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await session.sendText(firstPrompt);
      await session.waitForPane((pane) => pane.includes("Your prompt is saved.") && turnSettled(pane), TIMEOUT);
      await session.sendText(secondPrompt);
      await session.waitForText(`┋ ${secondPrompt}`, TIMEOUT);

      await session.sendText("/logout");
      await session.waitForPane(
        (pane) => pane.includes("No fx login session found.") || pane.includes("Signed out of fx."),
        TIMEOUT,
      );
      const scrollback = collapsedText(await session.captureFullScrollback());
      expect(scrollback, ctx).toContain(DROPPED_TWO_UNSTARTED_PROMPTS_NOTICE);
      const restoredPane = await session.waitForPane(
        (pane) => composerText(pane).includes(secondPrompt),
        TIMEOUT,
      );
      expect(composerText(restoredPane), ctx).toBe(`${firstPrompt}\n\n${secondPrompt}`);
      expect(restoredPane, ctx).not.toContain(`┋ ${secondPrompt}`);
      expect(gateway.requests, ctx).toHaveLength(0);

      await clearComposerWithDoubleEscape(session);
      await signInAndSelectBetaTeam(session);
      expect(savedTeamId(caseHome), ctx).toBe("team_beta");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendText(freshPrompt);
      await session.waitForReplyAndTurnEnd("FRESH_AFTER_HELD_LOGOUT_REPLY", TIMEOUT);
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${ACQUIRED_LOGIN_TOKEN}`);
      expect(gateway.requests[0]!.body, ctx).toContain(freshPrompt);
      expect(gateway.requests[0]!.body, ctx).not.toContain(firstPrompt);
      expect(gateway.requests[0]!.body, ctx).not.toContain(secondPrompt);
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );

  tmuxTest(
    "restoring a parked collapsed slash-prefixed paste keeps it collapsed and sends it as a prompt on Enter",
    async () => {
      home = mkdtempSync(join(tmpdir(), "fx-tui-logout-collapsed-paste-"));
      stderrPath = join(home, "stderr.log");
      writePrivateFile(stderrPath, "");
      const { caseHome, wsReal, tracePath } = createCaseDirs(home, "run");
      const marker = "RESTORED_COLLAPSED_MODEL_PASTE";
      const pastedPrompt = `/model ${marker} ${"x".repeat(1024)}`;
      const ctx = `trace=${tracePath}`;

      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("RESTORED_COLLAPSED_PASTE_REPLY"));
      oauth = startFakeOAuth(ACQUIRED_LOGIN_TOKEN, undefined, 3600, Number.POSITIVE_INFINITY, {
        rejectRefreshGrant: true,
        teams: PARKED_PROMPT_TEAMS,
      });
      seedExpiredTwoTeamLogin(caseHome, oauth.issuerUrl);
      writePrivateStoredApiKey(caseHome);
      writePrivateSettings(caseHome, {
        credential_source: "stored_key",
        workspaces: {
          [wsReal]: { credential_source: "fx_login" },
        },
      });

      session = await startFx(caseHome, stderrPath, gateway, oauth.issuerUrl, tracePath, parkedPromptEnv(), wsReal);
      await session.waitForComposer(TIMEOUT);
      await session.pasteText(pastedPrompt);
      const pastedPane = await session.waitForPane(
        (pane) => composerText(pane).includes("[Pasted text #"),
        TIMEOUT,
      );
      expect(composerText(pastedPane), ctx).not.toContain("/model ");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendKeys("Enter");
      const parkedPane = await session.waitForPane(
        (pane) => pane.includes("Your prompt is saved.") && turnSettled(pane),
        TIMEOUT,
      );
      expect(composerText(parkedPane), ctx).toBe("");
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendText("/logout");
      await session.waitForPane(
        (pane) => pane.includes("No fx login session found.") || pane.includes("Signed out of fx."),
        TIMEOUT,
      );
      const scrollbackAfterLogout = collapsedText(await session.captureFullScrollback());
      expect(scrollbackAfterLogout, ctx).toContain(DROPPED_UNSTARTED_PROMPT_NOTICE);
      const restoredPane = await session.waitForPane(
        (pane) => composerText(pane).includes("[Pasted text #"),
        TIMEOUT,
      );
      const restoredComposer = composerText(restoredPane);
      expect(restoredComposer, ctx).toMatch(/^\[Pasted text #\d+, 1 line\]$/);
      expect(restoredComposer, ctx).not.toContain("/model ");
      expect(restoredComposer, ctx).not.toContain(marker);
      expect(gateway.requests, ctx).toHaveLength(0);

      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("RESTORED_COLLAPSED_PASTE_REPLY", TIMEOUT);
      expect(gateway.requests, ctx).toHaveLength(1);
      expect(gateway.requests[0]!.headers.get("authorization"), ctx).toBe(`Bearer ${STORED_TOKEN}`);
      const textPart = gatewayUserMessageParts(gateway.requests[0]!.body).find((part) => part.type === "text")?.text ?? "";
      expect(textPart, ctx).toBe(pastedPrompt);
      expect(collapsedText(await session.captureFullScrollback()), ctx).not.toContain(
        "Slash commands can't include a collapsed paste.",
      );
      expect(readFileSync(stderrPath, "utf8"), ctx).toBe("");
    },
    60_000,
  );
});
