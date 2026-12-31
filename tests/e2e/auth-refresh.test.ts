import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { generateKeyPairSync } from "node:crypto";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { FX_BIN, cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  TITLE_GENERATION_MARKER,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeResponsesTitleDefault,
  fakeShellRun,
  shellQuote,
  startDynamicFakeGateway as startSharedDynamicFakeGateway,
  startFakeGateway as startSharedFakeGateway,
} from "./tmux-helpers";
import {
  bearer,
  rotateFxLogin,
  signInFxLoginToTeam,
  startFakeIssuer as startSharedFakeIssuer,
  storedFxLoginToken,
  unauthorized,
  writeFxLogin as writeSharedFxLogin,
} from "./fx-login-fakes";
import { endedLogLines, savedSessionIds } from "./saved-sessions";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { waitForFileState } from "./fixtures/shared-helpers";
import {
  authPath,
  barrier,
  savedLoginGone,
  refreshTokenFor,
  savedGeneration,
  seededRandom,
  sharedAskAnswer,
  sharedRefresh,
  spawnSharedAsk,
  startSharedLoginWorld as startSharedLoginWorldOnce,
  type SharedHoldResult,
  type SharedLoginWorld,
  type SharedProvider,
} from "./shared-login-fakes";
import { bunSpawnFx } from "./fx-spawn";
import {
  OLD_RECORD_CREDENTIAL,
  anyFxLoginStored,
  fxLoginCredentialPath,
  fxLoginStoreSnapshot,
  oldFxRecord,
  signInKeyedFxLogin,
  storedFxLogin,
  storedKeyedFxLogin,
} from "./fx-login-store";

// What a test here starts or makes is stopped or removed after the test, also
// when the test throws before its own try reaches its finally or times out,
// as Bun runs afterEach then too (RULES.md D7): each fake server, each temp
// home, and each stalled listener. A test
// that cleans up itself still does; stopping or removing twice does nothing.
// Every cleanup runs, newest first, also when one throws; the first error is
// thrown after the last, and the list is empty for the next test.
const afterTest: Array<() => void> = [];
function runAfterTest(): void {
  let failed = false;
  let firstError: unknown;
  for (const cleanup of afterTest.splice(0).reverse()) {
    try {
      cleanup();
    } catch (error) {
      if (!failed) firstError = error;
      failed = true;
    }
  }
  if (failed) throw firstError;
}
afterEach(runAfterTest);

function tempHome(prefix: string): string {
  const home = mkdtempSync(join(tmpdir(), prefix));
  afterTest.push(() => rmSync(home, { recursive: true, force: true }));
  return home;
}

function stopAfterTest<T extends { stop(): void }>(started: T): T {
  afterTest.push(() => started.stop());
  return started;
}

const startFakeGateway = (...args: Parameters<typeof startSharedFakeGateway>) => stopAfterTest(startSharedFakeGateway(...args));
const startDynamicFakeGateway = (...args: Parameters<typeof startSharedDynamicFakeGateway>) => stopAfterTest(startSharedDynamicFakeGateway(...args));
const startSharedLoginWorld = (...args: Parameters<typeof startSharedLoginWorldOnce>) => stopAfterTest(startSharedLoginWorldOnce(...args));
const startFakeIssuer = (...args: Parameters<typeof startSharedFakeIssuer>) => stopAfterTest(startSharedFakeIssuer(...args));

const TIMEOUT = 30_000;
const EXPIRED_REFRESH_TOKEN = "expired-refresh-token";
const RETRY_REFRESH_TOKEN = "retry-refresh-token";
const SELECTED_API_KEY = "selected-api-key";
const ISSUER_A_ACCESS_TOKEN = "issuer-a-access-token";

function writeFxLogin(
  home: string,
  issuer = "https://vercel.com",
  expiresAtMs = Date.now() - 60_000,
): void {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = join(fxDir, "auth.json");
  writeFileSync(
    authPath,
    JSON.stringify({
      version: 1,
      issuer,
      client_id: "test-client",
      access_token: "expired-access-token",
      refresh_token: "seeded-refresh-token",
      expires_at_ms: expiresAtMs,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: "team_1",
      team_slug: "example-team",
      fx_account: "acct_fixture",
    }) + "\n",
    { mode: 0o600 },
  );
  chmodSync(authPath, 0o600);
}

/// The login `writeFxLogin` seeds, saved in the login store as a new fx saves
/// it, for a test that checks the stored bytes with no old record to move.
function writeKeyedFxLogin(
  home: string,
  issuer = "https://vercel.com",
  expiresAtMs = Date.now() - 60_000,
): void {
  signInKeyedFxLogin(home, {
    issuer,
    client_id: "test-client",
    access_token: "expired-access-token",
    refresh_token: "seeded-refresh-token",
    expires_at_ms: expiresAtMs,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    team_id: "team_1",
    team_slug: "example-team",
  });
}

/**
 * A fake fx login issuer. `tokenReply`, when given, answers a refresh in
 * place of the default reply when it returns a response.
 */
function startFakeOAuth(
  tokens: string[],
  issuerPath = "",
  beforeTokenResponse?: () => Promise<void>,
  refreshTokens: string[] = [],
  tokenReply?: () => Response | undefined,
) {
  const requests: Array<{
    method: string;
    path: string;
    body: string;
    authorization: string | null;
  }> = [];
  // The replies still out; the stop below ends them, so a held reply never stays parked.
  const pending = new Set<() => void>();
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (request) => untilStopped(pending, (async () => {
      const url = new URL(request.url);
      const body = await request.text();
      requests.push({
        method: request.method,
        path: url.pathname,
        body,
        authorization: request.headers.get("authorization"),
      });
      const issuer = `http://127.0.0.1:${server.port}${issuerPath}`;
      if (url.pathname === `${issuerPath}/.well-known/openid-configuration`) {
        return Response.json({
          issuer,
          device_authorization_endpoint: `${issuer}/oauth/device`,
          token_endpoint: `${issuer}/oauth/token`,
          revocation_endpoint: `${issuer}/oauth/revoke`,
        });
      }
      if (url.pathname === `${issuerPath}/oauth/token`) {
        await beforeTokenResponse?.();
        const replaced = tokenReply?.();
        if (replaced) return replaced;
        const accessToken = tokens.shift();
        if (!accessToken) return new Response("unexpected refresh", { status: 500 });
        return Response.json({
          access_token: accessToken,
          refresh_token: refreshTokens.shift() ?? "rotated-refresh-token",
          expires_in: 3600,
          scope: "openid offline_access use:ai-gateway",
          token_type: "Bearer",
        });
      }
      if (url.pathname === `${issuerPath}/v2/teams`) {
        return Response.json({
          teams: [{ id: "team_1", slug: "vercel-labs", name: "Vercel Labs" }],
        });
      }
      if (url.pathname === `${issuerPath}/oauth/revoke`) {
        return Response.json({ revoked: true });
      }
      return new Response("not found", { status: 404 });
    })(), "fake OAuth issuer stopped"),
  });
  afterTest.push(() => { server.stop(true); endPending(pending); });
  return {
    issuerUrl: `http://127.0.0.1:${server.port}${issuerPath}`,
    // How many replies are still out: held by a test, or not sent yet.
    heldReplyCount() {
      return pending.size;
    },
    requests,
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
}

async function waitForFileText(path: string, text: string): Promise<void> {
  await waitForFileState(path, (state) => state?.includes(text) ?? false, { timeoutMs: 5_000, pollMs: 10, describe: JSON.stringify(text) });
}

// Two fx whose login expired together: the second waits while the first is
// still refreshing it, however slowly, and uses the login it saved.
test(
  "a second fx waits for another's slow login refresh and uses its login",
  async () => {
    const home = tempHome("fx-auth-refresh-slow-holder-e2e-");
    let markRefreshStarted = () => {};
    const refreshStarted = new Promise<void>((resolve) => {
      markRefreshStarted = resolve;
    });
    let tokenRequestCount = 0;
    // Answered 5 s late: longer than fx used to wait for the lock.
    const oauth = startFakeOAuth([ISSUER_A_ACCESS_TOKEN], "", async () => {
      tokenRequestCount += 1;
      markRefreshStarted();
      await Bun.sleep(5_000);
    });
    writeFxLogin(home, oauth.issuerUrl);
    const gateway = startFakeGateway([
      fakeGatewayFinalText("FIRST_ASK_DONE"),
      fakeGatewayFinalText("SECOND_ASK_DONE"),
    ]);
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };

    try {
      const first = runFx(["ask", "--json", "--no-save", "first"], { env, timeoutMs: TIMEOUT });
      await refreshStarted;
      const second = runFx(["ask", "--json", "--no-save", "second"], { env, timeoutMs: TIMEOUT });
      const [firstResult, secondResult] = await Promise.all([first, second]);
      expect(firstResult.code, `stdout: ${firstResult.stdout}\nstderr: ${firstResult.stderr}`).toBe(0);
      expect(secondResult.code, `stdout: ${secondResult.stdout}\nstderr: ${secondResult.stderr}`).toBe(0);
      expect(tokenRequestCount).toBe(1);
      expect(gateway.requests).toHaveLength(2);
      for (const request of gateway.requests) {
        expect(request.headers.get("authorization")).toBe(`Bearer ${ISSUER_A_ACCESS_TOKEN}`);
      }
    } finally {
      gateway.stop();
      oauth.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

type Subscription = "codex" | "grok";
const SUBSCRIPTION_ACCOUNT = "acct_refresh_e2e";

function subscriptionAccessToken(provider: Subscription, signature: string): string {
  if (provider === "grok") return `grok-${signature}`;
  const payload = Buffer.from(JSON.stringify({
    "https://api.openai.com/auth": { chatgpt_account_id: SUBSCRIPTION_ACCOUNT },
  })).toString("base64url");
  return `header.${payload}.${signature}`;
}

function subscriptionAuthPath(home: string, provider: Subscription): string {
  return join(home, ".fx", provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json");
}

/** `expiresAtMs` is JSON text, so it can hold an i64 that a JS number can't. */
function writeExpiredSubscriptionLogin(
  home: string,
  provider: Subscription,
  accessToken: string,
  expiresAtMs: number | string = String(Date.now() - 60_000),
): void {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = subscriptionAuthPath(home, provider);
  const login = JSON.stringify({
    version: 1,
    access_token: accessToken,
    refresh_token: `${provider}-refresh`,
    expires_at_ms: 0,
    account_id: SUBSCRIPTION_ACCOUNT,
  }).replace('"expires_at_ms":0', `"expires_at_ms":${expiresAtMs}`);
  writeFileSync(authPath, login + "\n", { mode: 0o600 });
  chmodSync(authPath, 0o600);
}

/**
 * Codex's or Grok's sign-in and model endpoints, answering refreshes after
 * `beforeTokenResponse`. `respond`, when given, answers model requests in
 * place of the default reply, and `tokenReply`, when given, is the body of
 * the refresh reply, sent with `tokenStatus`. A 3xx reply points back at the
 * token endpoint, so an fx that followed it would ask again. `userinfoReply`,
 * when given, answers the account lookup in place of the saved account when it
 * returns a response.
 */
function startFakeSubscription(
  provider: Subscription,
  refreshedAccessToken: string,
  beforeTokenResponse: () => Promise<void>,
  respond?: (request: Request) => Response,
  tokenReply?: string,
  tokenStatus = 200,
  userinfoReply?: () => Response | undefined,
) {
  const tokenRequests: string[] = [];
  /** Each refresh request's form body. */
  const tokenBodies: string[] = [];
  const userinfoRequests: string[] = [];
  /** Each model request's headers. */
  const modelRequests: string[] = [];
  // The replies still out; the stop below ends them, so a held reply never stays parked.
  const pending = new Set<() => void>();
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (request) => untilStopped(pending, (async () => {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        return Response.json(provider === "codex"
          ? { models: [{ slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 128000 }] }
          : { data: [{ id: "grok-4.20", model: "grok-4.20", api_backend: "responses", context_window: 1_000_000, supports_reasoning_effort: false, reasoning_efforts: [] }] });
      }
      if (path === "/modalities") {
        return Response.json({ models: [{ id: "grok-4.20", input_modalities: ["text"], output_modalities: ["text"] }] });
      }
      if (path === "/token") {
        tokenRequests.push(path);
        tokenBodies.push(await request.text());
        await beforeTokenResponse();
        if (tokenReply) {
          const headers: Record<string, string> = { "content-type": "application/json" };
          if (tokenStatus >= 300 && tokenStatus < 400) headers.location = "/token";
          return new Response(tokenReply, { status: tokenStatus, headers });
        }
        return Response.json({ access_token: refreshedAccessToken, refresh_token: `${provider}-refresh-next`, expires_in: 3600 });
      }
      if (path === "/userinfo") {
        userinfoRequests.push(path);
        const replaced = userinfoReply?.();
        if (replaced) return replaced;
        return Response.json({ sub: SUBSCRIPTION_ACCOUNT });
      }
      const body = await request.text();
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeResponsesTitleDefault();
      modelRequests.push(JSON.stringify([...request.headers.entries()]));
      if (respond) return respond(request);
      return new Response(
        `data: ${JSON.stringify({ type: "response.output_text.delta", delta: "SUBSCRIPTION_ASK_DONE" })}\n\n` +
          'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":4,"output_tokens":2}}}\n\n',
        { headers: { "content-type": "text/event-stream" } },
      );
    })(), "fake subscription server stopped"),
  });
  afterTest.push(() => { server.stop(true); endPending(pending); });
  const base = `http://127.0.0.1:${server.port}`;
  const env: Record<string, string> = provider === "codex"
    ? {
      FX_PROVIDER: "codex",
      FX_MODEL: "gpt-5.4-mini",
      FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${base}/responses`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/models`,
      FX_TEST_CHATGPT_TOKEN_URL: `${base}/token`,
    }
    : {
      FX_PROVIDER: "grok",
      FX_MODEL: "grok-4.20",
      FX_TEST_XAI_GROK_RESPONSES_URL: `${base}/responses`,
      FX_TEST_XAI_GROK_MODELS_URL: `${base}/models`,
      FX_TEST_XAI_GROK_MODALITIES_URL: `${base}/modalities`,
      FX_TEST_GROK_TOKEN_URL: `${base}/token`,
      FX_TEST_GROK_USERINFO_URL: `${base}/userinfo`,
    };
  return {
    tokenRequests,
    tokenBodies,
    userinfoRequests,
    modelRequests,
    env,
    // How many replies are still out: held by a test, or not sent yet.
    heldReplyCount() {
      return pending.size;
    },
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
}

// The Codex and Grok subscriptions refresh under a lock of their own, and a
// second fx waits for it the same way.
for (const provider of ["codex", "grok"] as const) {
  test(
    `a second fx waits for another's slow ${provider} login refresh and uses its login`,
    async () => {
      const home = tempHome(`fx-auth-refresh-slow-${provider}-e2e-`);
      let markRefreshStarted = () => {};
      const refreshStarted = new Promise<void>((resolve) => {
        markRefreshStarted = resolve;
      });
      const stale = subscriptionAccessToken(provider, "stale");
      const fresh = subscriptionAccessToken(provider, "fresh");
      // Answered 5 s late: longer than fx used to wait for the lock.
      const fake = startFakeSubscription(provider, fresh, async () => {
        markRefreshStarted();
        await Bun.sleep(5_000);
      });
      writeExpiredSubscriptionLogin(home, provider, stale);
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        ...fake.env,
      };

      try {
        const first = runFx(["ask", "--json", "--no-save", "first"], { env, timeoutMs: TIMEOUT });
        await refreshStarted;
        const second = runFx(["ask", "--json", "--no-save", "second"], { env, timeoutMs: TIMEOUT });
        const [firstResult, secondResult] = await Promise.all([first, second]);
        expect(firstResult.code, `stdout: ${firstResult.stdout}\nstderr: ${firstResult.stderr}`).toBe(0);
        expect(secondResult.code, `stdout: ${secondResult.stdout}\nstderr: ${secondResult.stderr}`).toBe(0);
        expect(fake.tokenRequests).toHaveLength(1);
        expect(fake.modelRequests).toHaveLength(2);
        for (const headers of fake.modelRequests) {
          expect(headers).toContain(fresh);
          expect(headers).not.toContain(stale);
        }
      } finally {
        gateway.stop();
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

// A Codex or Grok subscription's title request rejected with 401 is sent once
// more with the login another fx process stored, as an fx login's is, and
// never refreshes the subscription itself
// (tests/tla/session_title/SessionTitle.tla TitleGivesUpOnlyWhenUnrecoverable).
for (const provider of ["codex", "grok"] as const) {
  test(
    `a ${provider} title the subscription rejects is sent once more with the login another fx stored`,
    async () => {
      const home = tempHome(`fx-auth-refresh-title-${provider}-e2e-`);
      const stale = subscriptionAccessToken(provider, "stale");
      const fresh = subscriptionAccessToken(provider, "fresh");
      const titleAuthorizations: string[] = [];
      let tokenRequests = 0;
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          if (path === "/models") {
            return Response.json(provider === "codex"
              ? { models: [{ slug: "gpt-5.4-mini", visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 128000 }] }
              : { data: [{ id: "grok-4.20", model: "grok-4.20", api_backend: "responses", context_window: 1_000_000, supports_reasoning_effort: false, reasoning_efforts: [] }] });
          }
          if (path === "/modalities") {
            return Response.json({ models: [{ id: "grok-4.20", input_modalities: ["text"], output_modalities: ["text"] }] });
          }
          if (path === "/token") {
            tokenRequests += 1;
            return Response.json({ access_token: fresh, refresh_token: `${provider}-refresh-next`, expires_in: 3600 });
          }
          if (path === "/userinfo") return Response.json({ sub: SUBSCRIPTION_ACCOUNT });
          const body = await request.text();
          const authorization = request.headers.get("authorization") ?? "";
          const text = (delta: string) => new Response(
            `data: ${JSON.stringify({ type: "response.output_text.delta", delta })}\n\n` +
              'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":4,"output_tokens":2}}}\n\n',
            { headers: { "content-type": "text/event-stream" } },
          );
          if (body.includes(TITLE_GENERATION_MARKER)) {
            titleAuthorizations.push(authorization);
            if (authorization.includes(stale)) {
              // Another fx refreshed the subscription after this one read it.
              writeExpiredSubscriptionLogin(home, provider, fresh, Date.now() + 60 * 60 * 1000);
              return Response.json({ error: { message: "token expired" } }, { status: 401 });
            }
            return text("Renderer Loop Refactor");
          }
          return text("SUBSCRIPTION_ASK_DONE");
        },
      });
      afterTest.push(() => server.stop(true));
      const base = `http://127.0.0.1:${server.port}`;
      writeExpiredSubscriptionLogin(home, provider, stale, Date.now() + 60 * 60 * 1000);
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        ...(provider === "codex"
          ? {
            FX_PROVIDER: "codex",
            FX_MODEL: "gpt-5.4-mini",
            FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${base}/responses`,
            FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/models`,
            FX_TEST_CHATGPT_TOKEN_URL: `${base}/token`,
          }
          : {
            FX_PROVIDER: "grok",
            FX_MODEL: "grok-4.20",
            FX_TEST_XAI_GROK_RESPONSES_URL: `${base}/responses`,
            FX_TEST_XAI_GROK_MODELS_URL: `${base}/models`,
            FX_TEST_XAI_GROK_MODALITIES_URL: `${base}/modalities`,
            FX_TEST_GROK_TOKEN_URL: `${base}/token`,
            FX_TEST_GROK_USERINFO_URL: `${base}/userinfo`,
          }),
      };
      try {
        const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], { env, timeoutMs: TIMEOUT });
        expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
        expect(result.stdout).toContain("SUBSCRIPTION_ASK_DONE");
        expect(titleAuthorizations).toHaveLength(2);
        expect(titleAuthorizations[0]).toContain(stale);
        expect(titleAuthorizations[1]).toContain(fresh);
        expect(tokenRequests).toBe(0);
        const titles = savedSessionIds(home).flatMap((id) =>
          (endedLogLines(home, id) as any[]).filter((line) => line.kind === "set" && line.key === "title").map((line) => line.value)
        );
        expect(titles.at(-1)).toBe("Renderer Loop Refactor");
      } finally {
        gateway.stop();
        server.stop(true);
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

// A provider's error can quote the token it refused, and fx shows the error,
// so the token must not come with it.
for (const provider of ["codex", "grok"] as const) {
  test(
    `a ${provider} error that quotes the token fx sent shows without the token`,
    async () => {
      const home = tempHome(`fx-auth-error-mask-${provider}-e2e-`);
      const stale = subscriptionAccessToken(provider, "stale");
      const fresh = subscriptionAccessToken(provider, "fresh");
      const fake = startFakeSubscription(provider, fresh, async () => {}, (request) => {
        const token = (request.headers.get("authorization") ?? "").replace(/^Bearer /, "");
        return Response.json({ error: { message: `token ${token} is not allowed here` } }, { status: 400 });
      });
      writeExpiredSubscriptionLogin(home, provider, stale);
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        ...fake.env,
      };

      try {
        const result = await runFx(["ask", "--json", "--no-save", "hello"], { env, timeoutMs: TIMEOUT });
        const output = `${result.stdout}\n${result.stderr}`;
        expect(result.code, output).not.toBe(0);
        // fx sent the refreshed token, and the provider quoted it back.
        expect(fake.modelRequests.some((headers) => headers.includes(fresh))).toBe(true);
        expect(output).toContain("is not allowed here");
        expect(output).not.toContain(fresh);
      } finally {
        gateway.stop();
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

// A reply's error event can quote the token too, and fx cuts its detail to
// 597 bytes, then "...", and its trace to 240 bytes. A cut inside the token
// must show none of its bytes, as the mask of a whole token shows none.
for (const provider of ["codex", "grok"] as const) {
  test(
    `a ${provider} error event that quotes the token fx sent across the detail's cut shows none of its bytes`,
    async () => {
      const home = tempHome(`fx-auth-error-cut-${provider}-e2e-`);
      const stale = subscriptionAccessToken(provider, "stale");
      const fresh = subscriptionAccessToken(provider, "fresh-cut-0123456789");
      // The detail reads `invalid_api_key: <message>` and quotes the token
      // twice: at byte 236, across the trace's cut, and at byte 580, so the
      // detail's cut keeps the token's first 17 bytes.
      const detailPrefix = "invalid_api_key: ";
      const tokenStart = 236;
      const secondTokenStart = 580;
      const kept = 597 - secondTokenStart;
      const fake = startFakeSubscription(provider, fresh, async () => {}, (request) => {
        const token = (request.headers.get("authorization") ?? "").replace(/^Bearer /, "");
        const first = `${"x".repeat(tokenStart - detailPrefix.length - 1)} ${token} `;
        const message = `${first}${"x".repeat(secondTokenStart - detailPrefix.length - first.length - 1)} ${token} ${"y".repeat(40)}`;
        const event = { type: "error", code: "invalid_api_key", message, sequence_number: 0 };
        return new Response(`event: error\ndata: ${JSON.stringify(event)}\n\n`, { headers: { "content-type": "text/event-stream" } });
      });
      writeExpiredSubscriptionLogin(home, provider, stale);
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);
      const tracePath = join(home, "trace.log");
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "agent,core,gateway,stream",
        ...fake.env,
      };

      try {
        const result = await runFx(["ask", "--json", "--no-save", "hello"], { env, timeoutMs: TIMEOUT });
        const output = `${result.stdout}\n${result.stderr}`;
        expect(result.code, output).toBe(1);
        // fx sent the refreshed token, and the provider quoted it back.
        expect(fake.modelRequests.some((headers) => headers.includes(fresh))).toBe(true);
        const notices = JSON.parse(result.stdout).notices.map((notice: { text: string }) => notice.text).join("\n");
        const routeFailure = readFileSync(tracePath, "utf8").split("\n").find((line) => line.includes("event=route_failure")) ?? "";
        // The cut shows the token's first bytes as asterisks, as a whole token's mask shows them.
        const cutToken = ` ${"*".repeat(kept)}...`;
        expect(notices, output).toContain(cutToken);
        expect(result.stderr).toContain(cutToken);
        // The trace keeps the detail's first 240 bytes, 4 of them the token's.
        expect(routeFailure).toContain(`detail=${detailPrefix}x`);
        expect(routeFailure).toContain(`x ${"*".repeat(240 - tokenStart)}`);
        for (const place of [result.stdout, result.stderr, routeFailure]) expect(place).not.toContain(fresh.slice(0, 8));
      } finally {
        gateway.stop();
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

test(
  "logout cannot be undone by an in-flight login refresh",
  async () => {
    const home = tempHome("fx-auth-refresh-logout-race-e2e-");
    const contentionPath = join(home, ".fx", "auth-lock-contention");
    let releaseRefresh = () => {};
    const refreshMayFinish = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    let markRefreshStarted = () => {};
    const refreshStarted = new Promise<void>((resolve) => {
      markRefreshStarted = resolve;
    });
    let tokenRequestCount = 0;
    const oauth = startFakeOAuth(
      [EXPIRED_REFRESH_TOKEN],
      "",
      async () => {
        tokenRequestCount += 1;
        markRefreshStarted();
        await refreshMayFinish;
      },
    );
    writeFxLogin(home, oauth.issuerUrl);
    const gateway = startFakeGateway([
      fakeGatewayFinalText("REFRESH_COMPLETED_BEFORE_LOGOUT"),
    ]);
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };

    try {
      const ask = runFx(
        ["ask", "--json", "--no-save", "refresh while logout waits"],
        { env, timeoutMs: TIMEOUT },
      );
      await refreshStarted;
      const logout = runFx(["logout"], {
        env: {
          ...env,
          FX_TEST_AUTH_LOCK_CONTENTION: "1",
        },
        timeoutMs: TIMEOUT,
      });
      await waitForFileText(contentionPath, "contended");
      releaseRefresh();

      const [askResult, logoutResult] = await Promise.all([ask, logout]);
      // The ask reads the login again for its turn. It either reads it before
      // the logout deletes it, or after, and then it's signed out: never a
      // store it can't read.
      if (askResult.code !== 0) {
        expect(
          JSON.parse(askResult.stdout).error,
          `stdout: ${askResult.stdout}\nstderr: ${askResult.stderr}`,
        ).toBe("MissingCredentials");
      }
      expect(
        logoutResult.code,
        `stdout: ${logoutResult.stdout}\nstderr: ${logoutResult.stderr}`,
      ).toBe(0);
      expect(logoutResult.stdout).toBe("Signed out of fx.\n");
      expect(tokenRequestCount).toBe(1);
      expect(anyFxLoginStored(home)).toBe(false);
      const revocations = oauth.requests.filter(
        (request) => request.path === "/oauth/revoke",
      );
      expect(revocations).toHaveLength(2);
      expect(revocations[0].body).toContain("token=rotated-refresh-token");
      expect(revocations[1].body).toContain(
        `token=${EXPIRED_REFRESH_TOKEN}`,
      );
    } finally {
      releaseRefresh();
      gateway.stop();
      oauth.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "fx ask refreshes an expired login then forces one refresh and retry after 401",
  async () => {
    const home = tempHome("fx-auth-refresh-e2e-");
    const oauth = startFakeOAuth(
      [EXPIRED_REFRESH_TOKEN, RETRY_REFRESH_TOKEN],
      "",
      undefined,
      ["first-rotated-refresh-token", "second-rotated-refresh-token"],
    );
    writeFxLogin(home, oauth.issuerUrl);
    const gateway = startFakeGateway([
      new Response(JSON.stringify({ error: { message: "expired" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
      fakeGatewayFinalText("REFRESHED_LOGIN_RESPONSE"),
    ]);

    try {
      const result = await runFx(
        ["ask", "--json", "--no-save", "exercise the refreshed login"],
        {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          timeoutMs: TIMEOUT,
        },
      );

      expect(
        result.code,
        `stdout: ${result.stdout}\nstderr: ${result.stderr}`,
      ).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("REFRESHED_LOGIN_RESPONSE");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[0].headers.get("authorization")).toBe(
        `Bearer ${EXPIRED_REFRESH_TOKEN}`,
      );
      expect(gateway.requests[1].headers.get("authorization")).toBe(
        `Bearer ${RETRY_REFRESH_TOKEN}`,
      );
      expect(
        oauth.requests.map((request) => `${request.method} ${request.path}`),
      ).toEqual([
        "GET /.well-known/openid-configuration",
        "POST /oauth/token",
        "GET /.well-known/openid-configuration",
        "POST /oauth/token",
      ]);
      expect(oauth.requests[1].body).toContain("client_id=test-client");
      expect(oauth.requests[1].body).toContain("refresh_token=seeded-refresh-token");
      expect(oauth.requests[3].body).toContain("client_id=test-client");
      expect(oauth.requests[3].body).toContain("refresh_token=first-rotated-refresh-token");

      const persisted = storedFxLogin(home)!;
      expect(persisted.access_token).toBe(RETRY_REFRESH_TOKEN);
      expect(persisted.refresh_token).toBe("second-rotated-refresh-token");
      expect(result.stdout).not.toContain(EXPIRED_REFRESH_TOKEN);
      expect(result.stdout).not.toContain(RETRY_REFRESH_TOKEN);
      expect(result.stderr).not.toContain(EXPIRED_REFRESH_TOKEN);
      expect(result.stderr).not.toContain(RETRY_REFRESH_TOKEN);
    } finally {
      gateway.stop();
      oauth.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "fx ask replays a rejected request with the login another fx already renewed, without refreshing",
  async () => {
    const home = tempHome("fx-auth-renewed-elsewhere-");
    const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    writeSharedFxLogin(home, issuer.issuerUrl, "launch-token");
    let mainRequests = 0;
    // Another fx renews the shared login after this one read it, so the
    // gateway rejects the copy this one sends first.
    const gateway = startDynamicFakeGateway(() => {
      mainRequests += 1;
      if (mainRequests > 1) return fakeGatewayFinalText("RENEWED_ELSEWHERE_RESPONSE");
      rotateFxLogin(home, "other-fx-token");
      return unauthorized();
    });

    try {
      const result = await runFx(["ask", "--json", "--no-save", "exercise the shared login"], {
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        },
        timeoutMs: TIMEOUT,
      });

      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("RENEWED_ELSEWHERE_RESPONSE");
      expect(gateway.requests.map((request) => bearer(request.headers))).toEqual(["launch-token", "other-fx-token"]);
      expect(issuer.refreshes).toHaveLength(0);
      expect(storedFxLoginToken(home)).toBe("other-fx-token");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "fx ask does not refresh the login another fx signed in to another team when its request is rejected",
  async () => {
    const home = tempHome("fx-auth-other-team-");
    const issuer = startFakeIssuer({ refresh: () => "own-team-refresh" });
    writeSharedFxLogin(home, issuer.issuerUrl, "launch-token");
    let mainRequests = 0;
    // Another fx signs the shared login in to another team, and the gateway
    // rejects the token this one sends.
    const gateway = startDynamicFakeGateway(() => {
      mainRequests += 1;
      if (mainRequests === 1) signInFxLoginToTeam(home, "other-team-token", "team_other");
      return unauthorized();
    });

    try {
      const result = await runFx(["ask", "--json", "--no-save", "exercise the shared login"], {
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        },
        timeoutMs: TIMEOUT,
      });

      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).not.toBe(0);
      // The other team's sign-in is kept beside this team's login
      // (`tests/tla/auth/LoginPerTeam.tla` NoLostLogin), so the refused token
      // is this team's own: fx renews that login once and sends it once more.
      // The other team's login is never sent and never redeemed.
      expect(gateway.requests.map((request) => bearer(request.headers))).toEqual(["launch-token", "own-team-refresh"]);
      expect(issuer.refreshes).toHaveLength(1);
      expect(issuer.refreshes[0]!.body).toContain("refresh_token=seeded-refresh-token");
      expect(issuer.refreshes[0]!.body).not.toContain("other-team-token");
      expect(storedFxLoginToken(home)).toBe("other-team-token");
      expect(storedKeyedFxLogin(home, "team_other")?.refresh_token).toBe("other-team-token-refresh");
      // This team's login is the old record, renewed in place.
      expect(oldFxRecord(home)?.access_token).toBe("own-team-refresh");
    } finally {
      gateway.stop();
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "status and doctor report an expired login instead of refreshing it",
  async () => {
    const home = tempHome("fx-auth-expired-report-e2e-");
    const oauth = startFakeOAuth([EXPIRED_REFRESH_TOKEN]);
    writeKeyedFxLogin(home, oauth.issuerUrl);
    const seededStore = fxLoginStoreSnapshot(home);
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
    };

    try {
      const status = await runFx(["status", "--json"], { env, timeoutMs: TIMEOUT });
      expect(
        status.code,
        `stdout: ${status.stdout}\nstderr: ${status.stderr}`,
      ).toBe(0);
      const statusJson = JSON.parse(status.stdout);
      expect(statusJson.auth).toBe("fx login");
      expect(statusJson.auth_expired).toBe(true);
      expect(statusJson.auth_refreshable).toBe(true);

      const doctor = await runFx(["doctor", "auth", "--json"], { env, timeoutMs: TIMEOUT });
      expect(doctor.code).toBe(0);
      const doctorJson = JSON.parse(doctor.stdout);
      expect(doctorJson.auth).toBe("fx login");
      expect(doctorJson.auth_expired).toBe(true);
      const authCheck = doctorJson.checks.find(
        (check: { name: string }) => check.name === "auth",
      );
      expect(authCheck.status).toBe("warn");
      expect(authCheck.detail).toContain("session expired");

      // A read-only diagnostic must neither contact the issuer nor rewrite the session.
      expect(oauth.requests).toEqual([]);
      expect(fxLoginStoreSnapshot(home)).toEqual(seededStore);
      expect(status.stdout).not.toContain("expired-access-token");
      expect(doctor.stdout).not.toContain("expired-access-token");
    } finally {
      oauth.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "fx ask keeps a failed API key selected when login also exists",
  async () => {
    const home = tempHome("fx-auth-source-failure-e2e-");
    const tracePath = join(home, "trace.log");
    writeFileSync(tracePath, "");
    writeFxLogin(home);
    const gateway = startFakeGateway([
      new Response(JSON.stringify({
        error: {
          message: `rejected ${SELECTED_API_KEY} while ${EXPIRED_REFRESH_TOKEN} exists`,
        },
      }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
    ]);

    try {
      const result = await runFx(
        ["ask", "--json", "--no-save", "keep the selected API key"],
        {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: SELECTED_API_KEY,
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_TRACE_LOG: tracePath,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(1);
      expect(result.stderr).toContain(
        "AI_GATEWAY_API_KEY authentication failed · HTTP 401",
      );
      const output = JSON.parse(result.stdout);
      expect(output.exit_code).toBe(1);
      expect(output.output).toBe(
        "AI_GATEWAY_API_KEY authentication failed · HTTP 401\n",
      );
      expect(output.auth_failure).toEqual({
        source: "AI_GATEWAY_API_KEY",
        reason: "http_unauthorized",
        http_status: 401,
      });
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0].headers.get("authorization")).toBe(
        `Bearer ${SELECTED_API_KEY}`,
      );
      expect(result.stdout).not.toContain(SELECTED_API_KEY);
      expect(result.stdout).not.toContain(EXPIRED_REFRESH_TOKEN);
      expect(result.stderr).not.toContain(SELECTED_API_KEY);
      expect(result.stderr).not.toContain(EXPIRED_REFRESH_TOKEN);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain(SELECTED_API_KEY);
      expect(trace).not.toContain(EXPIRED_REFRESH_TOKEN);
    } finally {
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "saved API-key 401 keeps the rejected prompt as a new session, which resume last opens",
  async () => {
    const root = realpathSync(tempHome("fx-auth-empty-session-e2e-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home);
    mkdirSync(workspace);
    const gateway = startFakeGateway([
      fakeGatewayFinalText("SEED_SESSION_RESPONSE"),
      new Response(JSON.stringify({ error: { message: "rejected" } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
      fakeGatewayFinalText("RESUMED_SESSION_RESPONSE"),
    ]);
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: SELECTED_API_KEY,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };

    try {
      const seed = await runFx(
        ["ask", "--json", "--auto", "Persist the seed session."],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(
        seed.code,
        `stdout: ${seed.stdout}\nstderr: ${seed.stderr}`,
      ).toBe(0);
      expect(seed.stderr).toBe("");
      const seedJson = JSON.parse(seed.stdout);
      expect(seedJson.output).toContain("SEED_SESSION_RESPONSE");
      expect(seedJson.session_id.length).toBeGreaterThan(0);
      const seedSessionId = seedJson.session_id as string;
      expect(savedSessionIds(home)).toEqual([seedSessionId]);

      const rejected = await runFx(
        ["ask", "--json", "--auto", "Reject this new saved session."],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(rejected.code).toBe(1);
      expect(rejected.stderr).toBe(
        "fx ask: AI_GATEWAY_API_KEY authentication failed · HTTP 401\n",
      );
      const rejectedJson = JSON.parse(rejected.stdout);
      expect(rejectedJson).toMatchObject({ exit_code: 1, steps: 0, tool_calls: [] });
      expect(rejectedJson.error).toBeUndefined();
      // The rejected prompt is kept, as any interrupted turn is (D1).
      const rejectedSessionId = rejectedJson.session_id as string;
      expect(rejectedSessionId.length).toBeGreaterThan(0);
      expect(rejectedSessionId).not.toBe(seedSessionId);
      expect(savedSessionIds(home).sort()).toEqual([seedSessionId, rejectedSessionId].sort());
      expect(gateway.requests).toHaveLength(2);

      const sessionsResult = await runFx(
        ["sessions", "--json"],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(sessionsResult.code).toBe(0);
      expect(sessionsResult.stderr).toBe("");
      const sessions = JSON.parse(sessionsResult.stdout);
      expect(sessions.sessions.map((session: { id: string }) => session.id)).toEqual([rejectedSessionId, seedSessionId]);
      expect(sessions.sessions[1].history_len).toBe(1);
      expect(gateway.requests).toHaveLength(2);

      const resumed = await runFx(
        ["ask", "--json", "--auto", "--resume", "last", "Continue after the rejected request."],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(
        resumed.code,
        `stdout: ${resumed.stdout}\nstderr: ${resumed.stderr}`,
      ).toBe(0);
      expect(resumed.stderr).toBe("");
      const resumedJson = JSON.parse(resumed.stdout);
      expect(resumedJson.session_id).toBe(rejectedSessionId);
      expect(resumedJson.output).toContain("RESUMED_SESSION_RESPONSE");
      expect(gateway.requests).toHaveLength(3);

      const detail = await runFx(
        ["session", "--id", seedSessionId, "--json"],
        { cwd: workspace, env, timeoutMs: TIMEOUT },
      );
      expect(detail.code).toBe(0);
      expect(detail.stderr).toBe("");
      expect(JSON.parse(detail.stdout).history_len).toBe(1);

      expect(gateway.requests[0].body).toContain("Persist the seed session.");
      expect(gateway.requests[1].body).toContain("Reject this new saved session.");
      expect(gateway.requests[1].body).not.toContain("SEED_SESSION_RESPONSE");
      expect(gateway.requests[2].body).toContain("Continue after the rejected request.");
      expect(gateway.requests[2].body).not.toContain("SEED_SESSION_RESPONSE");
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "OAuth sessions keep using their saved issuer when configuration changes",
  async () => {
    const home = tempHome("fx-auth-saved-issuer-e2e-");
    const issuerA = startFakeOAuth([ISSUER_A_ACCESS_TOKEN]);
    const issuerB = startFakeOAuth(["issuer-b-access-token"]);
    const gateway = startFakeGateway([]);
    writeFxLogin(home, issuerA.issuerUrl);

    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_OAUTH_ISSUER_URL: issuerB.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };

    try {
      const teams = await runFx(["teams"], { env, timeoutMs: TIMEOUT });
      expect(
        teams.code,
        `stdout: ${teams.stdout}\nstderr: ${teams.stderr}`,
      ).toBe(0);
      expect(teams.stdout).toBe(
        "Selected Vercel team: Vercel Labs (vercel-labs).\n",
      );
      expect(teams.stderr).toBe("");

      const persisted = storedFxLogin(home);
      expect(persisted).toMatchObject({
        issuer: issuerA.issuerUrl,
        access_token: ISSUER_A_ACCESS_TOKEN,
        refresh_token: "rotated-refresh-token",
        team_id: "team_1",
        team_slug: "vercel-labs",
      });

      const logout = await runFx(["logout"], { env, timeoutMs: TIMEOUT });
      expect(logout.code).toBe(0);
      expect(logout.stdout).toBe("Signed out of fx.\n");
      expect(logout.stderr).toBe("");

      expect(
        issuerA.requests.map((request) => `${request.method} ${request.path}`),
      ).toEqual([
        "GET /.well-known/openid-configuration",
        "POST /oauth/token",
        "GET /v2/teams",
        "GET /.well-known/openid-configuration",
        "POST /oauth/revoke",
        "POST /oauth/revoke",
      ]);
      expect(issuerA.requests[1].body).toContain(
        "refresh_token=seeded-refresh-token",
      );
      expect(issuerA.requests[2].authorization).toBe(
        `Bearer ${ISSUER_A_ACCESS_TOKEN}`,
      );
      expect(issuerA.requests[4].body).toContain(
        "token=rotated-refresh-token",
      );
      expect(issuerA.requests[5].body).toContain(
        `token=${ISSUER_A_ACCESS_TOKEN}`,
      );
      expect(issuerB.requests).toEqual([]);

      for (const output of [
        teams.stdout,
        teams.stderr,
        logout.stdout,
        logout.stderr,
      ]) {
        expect(output).not.toContain(ISSUER_A_ACCESS_TOKEN);
        expect(output).not.toContain("seeded-refresh-token");
        expect(output).not.toContain("rotated-refresh-token");
      }
    } finally {
      gateway.stop();
      issuerA.stop();
      issuerB.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "invalid saved OAuth issuers receive no access or refresh token",
  async () => {
    const home = tempHome("fx-auth-invalid-issuer-e2e-");
    const invalidIssuer = startFakeOAuth([], "/tenant");
    writeFxLogin(
      home,
      invalidIssuer.issuerUrl,
      Date.now() + 60 * 60 * 1000,
    );

    try {
      const logout = await runFx(["logout"], {
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
        },
        timeoutMs: TIMEOUT,
      });

      expect(logout.code).toBe(0);
      expect(logout.stdout).toBe("Signed out of fx.\n");
      expect(logout.stderr).toBe("");
      expect(invalidIssuer.requests).toEqual([]);
      expect(logout.stdout).not.toContain("expired-access-token");
      expect(logout.stdout).not.toContain("seeded-refresh-token");
      expect(logout.stderr).not.toContain("expired-access-token");
      expect(logout.stderr).not.toContain("seeded-refresh-token");
    } finally {
      invalidIssuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

// fx processes that share one saved fx login (tests/e2e/shared-login-fakes.ts).
// The fake issuer rotates the refresh token on every refresh and the gateway
// then takes only the newest access token, so one process's refresh leaves
// the others holding a token the gateway rejects. A 401 rotates the login
// only when the saved token is the one the gateway rejected, or is past its
// refresh deadline; otherwise fx retries with the login another process
// saved (`tests/tla/auth/SharedLoginRefresh.tla` NoRedundantRotation).

const SHARED_TIMEOUT = 60_000;

type SharedHold = (label: string, attempt: number) => Promise<SharedHoldResult> | SharedHoldResult;

async function inSharedLogin(
  name: string,
  issuer: Parameters<typeof startSharedLoginWorld>[0]["issuer"],
  run: (world: SharedLoginWorld, hooks: { hold?: SharedHold }) => Promise<void>,
  provider: SharedProvider = "fx",
): Promise<void> {
  const home = tempHome(`fx-shared-login-${name}-`);
  const hooks: { hold?: SharedHold } = {};
  let world: SharedLoginWorld | undefined;
  try {
    world = startSharedLoginWorld({ home, provider, issuer, hold: (label, attempt) => hooks.hold?.(label, attempt) });
    await run(world, hooks);
  } finally {
    world?.stop();
    rmSync(home, { recursive: true, force: true });
  }
}

function described(result: { code: number | null; stdout: string; stderr: string }): string {
  return `exit ${result.code}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
}

/** The token generations each process sent, or that the gateway accepted. */
function tokensBy(world: SharedLoginWorld, kind: "send" | "accepted"): Record<string, number[]> {
  const by: Record<string, number[]> = {};
  for (const e of world.events) {
    if (kind === "send" && e.event === "send") (by[e.data.p] ??= []).push(e.data.tok);
    if (kind === "accepted" && e.event === "answer" && e.data.ok) (by[e.data.p] ??= []).push(e.data.tok);
  }
  return by;
}

async function waitUntil(what: string, condition: () => boolean, timeoutMs = 20_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(10);
  }
}

/**
 * `count` processes holding generation 0, which the gateway no longer takes,
 * all get their 401 at once. Each must exit 0 on generation 1, the one
 * refresh between them.
 */
async function expectOneSharedRefresh(
  name: string,
  count: number,
  opts: { issuerDelayMs?: () => number; answerDelayMs?: () => number; provider?: SharedProvider } = {},
): Promise<void> {
  const provider = opts.provider ?? "fx";
  const allSent = barrier(count);
  await inSharedLogin(
    name,
    { beforeAnswer: async () => { if (opts.issuerDelayMs) await Bun.sleep(opts.issuerDelayMs()); } },
    async (world, hooks) => {
      hooks.hold = async (_label, attempt) => {
        if (attempt !== 0) return;
        await allSent();
        if (opts.answerDelayMs) await Bun.sleep(opts.answerDelayMs());
      };
      world.revoke(0);
      const labels = Array.from({ length: count }, (_, i) => `p${i + 1}`);
      const asks = labels.map((label) => spawnSharedAsk(world, label));
      const results = await Promise.all(asks.map((ask) => ask.done));
      for (const [i, result] of results.entries()) {
        expect(result.code, described(result)).toBe(0);
        expect(JSON.parse(result.stdout).output).toContain(sharedAskAnswer(labels[i]!));
      }
      expect(world.tokenRequests).toEqual([refreshTokenFor(provider, 0)]);
      expect(tokensBy(world, "accepted")).toEqual(Object.fromEntries(labels.map((label) => [label, [1]])));
      expect(savedGeneration(world.home, provider)).toBe(1);
    },
    provider,
  );
}

test(
  "two fx processes that get a 401 together share one refresh of their login",
  () => expectOneSharedRefresh("together", 2),
  SHARED_TIMEOUT,
);

test(
  "an fx whose token another fx replaced uses the login another fx saved after a 401",
  () =>
    inSharedLogin("replaced", {}, async (world, hooks) => {
      hooks.hold = (_label, attempt) => {
        if (attempt === 0) world.replaceOutside();
      };
      const result = await spawnSharedAsk(world, "p1").done;
      expect(result.code, described(result)).toBe(0);
      expect(world.tokenRequests).toEqual([]);
      expect(tokensBy(world, "send")).toEqual({ p1: [0, 1] });
      expect(tokensBy(world, "accepted")).toEqual({ p1: [1] });
      expect(savedGeneration(world.home)).toBe(1);
    }),
  SHARED_TIMEOUT,
);

// The saved login's refresh deadline is a minute before expires_at_ms
// (src/core/auth/oauth_session.zig expiry_skew_ms). These two put it half a
// minute to either side of now instead of waiting for it.
test(
  "a 401 rotates a login another fx saved once it is past its refresh deadline",
  () =>
    inSharedLogin("past-deadline", {}, async (world, hooks) => {
      hooks.hold = (_label, attempt) => {
        if (attempt === 0) world.replaceOutside(Date.now() + 30_000);
      };
      const result = await spawnSharedAsk(world, "p1").done;
      expect(result.code, described(result)).toBe(0);
      expect(world.tokenRequests).toEqual([sharedRefresh(1)]);
      expect(tokensBy(world, "accepted")).toEqual({ p1: [2] });
      expect(savedGeneration(world.home)).toBe(2);
    }),
  SHARED_TIMEOUT,
);

test(
  "a 401 uses a login another fx saved just before its refresh deadline",
  () =>
    inSharedLogin("before-deadline", {}, async (world, hooks) => {
      hooks.hold = (_label, attempt) => {
        if (attempt === 0) world.replaceOutside(Date.now() + 90_000);
      };
      const result = await spawnSharedAsk(world, "p1").done;
      expect(result.code, described(result)).toBe(0);
      expect(world.tokenRequests).toEqual([]);
      expect(tokensBy(world, "accepted")).toEqual({ p1: [1] });
    }),
  SHARED_TIMEOUT,
);

test(
  "a saved login the gateway rejects too ends the ask without another refresh or retry",
  () =>
    inSharedLogin("both-rejected", {}, async (world, hooks) => {
      hooks.hold = (_label, attempt) => {
        if (attempt !== 0) return;
        world.replaceOutside();
        world.revoke(1);
      };
      const result = await spawnSharedAsk(world, "p1").done;
      expect(result.code, described(result)).not.toBe(0);
      expect(world.tokenRequests).toEqual([]);
      expect(tokensBy(world, "send")).toEqual({ p1: [0, 1] });
      expect(tokensBy(world, "accepted")).toEqual({});
      expect(savedGeneration(world.home)).toBe(1);
    }),
  SHARED_TIMEOUT,
);

test(
  "a 401 after the saved login was signed out refreshes nothing and asks to sign in",
  () =>
    inSharedLogin("signed-out", {}, async (world, hooks) => {
      hooks.hold = (_label, attempt) => {
        if (attempt !== 0) return;
        // Signing out elsewhere deletes the saved login and its tokens stop working.
        world.removeSaved();
        world.revoke(0);
      };
      const result = await spawnSharedAsk(world, "p1").done;
      expect(result.code, described(result)).not.toBe(0);
      expect(world.tokenRequests).toEqual([]);
      expect(tokensBy(world, "send")).toEqual({ p1: [0] });
      expect(savedLoginGone(world.home)).toBe(true);
    }),
  SHARED_TIMEOUT,
);

test(
  "a refused refresh of the rejected login retires it",
  () =>
    inSharedLogin("refused", { refuseAll: true }, async (world) => {
      world.revoke(0);
      const result = await spawnSharedAsk(world, "p1").done;
      expect(result.code, described(result)).not.toBe(0);
      expect(world.tokenRequests).toEqual([sharedRefresh(0)]);
      expect(savedLoginGone(world.home)).toBe(true);
    }),
  SHARED_TIMEOUT,
);

test(
  "a second fx waits for a slow refresh another fx started and uses its login",
  () => expectOneSharedRefresh("slow-issuer", 2, { issuerDelayMs: () => 2_000 }),
  SHARED_TIMEOUT,
);

test(
  "when the first refresh fails, the next fx holding the rejected login refreshes it",
  () =>
    inSharedLogin("issuer-500", { failWith: (index) => (index === 0 ? 500 : null) }, async (world, hooks) => {
      const bothSent = barrier(2);
      hooks.hold = async (_label, attempt) => {
        if (attempt === 0) await bothSent();
      };
      world.revoke(0);
      const results = await Promise.all(["p1", "p2"].map((label) => spawnSharedAsk(world, label).done));
      expect(results.filter((result) => result.code === 0), results.map(described).join("\n")).toHaveLength(1);
      expect(world.tokenRequests).toEqual([sharedRefresh(0), sharedRefresh(0)]);
      expect(savedGeneration(world.home)).toBe(1);
    }),
  SHARED_TIMEOUT,
);

test(
  "an fx killed after it saved a refreshed login leaves it to the next fx, which refreshes nothing",
  () =>
    inSharedLogin("killed-after-save", {}, async (world, hooks) => {
      const bothSent = barrier(2);
      let markKilled = () => {};
      const killed = new Promise<void>((resolve) => {
        markKilled = resolve;
      });
      hooks.hold = async (label, attempt) => {
        if (attempt === 0) {
          await bothSent();
          if (label === "p2") await killed;
        } else if (label === "p1") {
          // p1's retry, sent after it saved the refreshed login, never gets an answer.
          await killed;
          return "drop";
        }
      };
      world.revoke(0);
      const p1 = spawnSharedAsk(world, "p1");
      const p2 = spawnSharedAsk(world, "p2");
      await waitUntil("p1's retry", () => world.events.some((e) => e.event === "send" && e.data.p === "p1" && e.data.tok === 1));
      expect(savedGeneration(world.home)).toBe(1);
      p1.kill();
      world.noteKill("p1");
      await p1.done;
      markKilled();
      const result = await p2.done;
      expect(result.code, described(result)).toBe(0);
      expect(world.tokenRequests).toEqual([sharedRefresh(0)]);
      expect(tokensBy(world, "accepted")).toEqual({ p2: [1] });
      expect(savedGeneration(world.home)).toBe(1);
    }),
  SHARED_TIMEOUT,
);

test(
  "an fx killed while its refresh is in flight leaves the saved login whole for the next fx",
  async () => {
    let markKilled = () => {};
    const killed = new Promise<void>((resolve) => {
      markKilled = resolve;
    });
    await inSharedLogin(
      "killed-mid-refresh",
      { reuseGrace: true, beforeAnswer: async (index) => { if (index === 0) await killed; } },
      async (world, hooks) => {
        const bothSent = barrier(2);
        hooks.hold = async (label, attempt) => {
          if (attempt !== 0) return;
          await bothSent();
          if (label === "p2") await killed;
        };
        world.revoke(0);
        const p1 = spawnSharedAsk(world, "p1");
        const p2 = spawnSharedAsk(world, "p2");
        await waitUntil("p1's refresh", () => world.tokenRequests.length === 1);
        p1.kill();
        world.noteKill("p1");
        await p1.done;
        expect(savedGeneration(world.home)).toBe(0);
        markKilled();
        const result = await p2.done;
        expect(result.code, described(result)).toBe(0);
        expect(world.tokenRequests).toEqual([sharedRefresh(0), sharedRefresh(0)]);
        expect(tokensBy(world, "accepted")).toEqual({ p2: [2] });
        expect(savedGeneration(world.home)).toBe(2);
      },
    );
  },
  SHARED_TIMEOUT,
);

// FX_AUTH_REFRESH_RACE_ROUNDS and FX_AUTH_REFRESH_RACE_SEED replay a run; the
// seed is printed so a failing interleaving can be run again.
test(
  "fx processes that get a 401 together share one refresh however their requests interleave",
  async () => {
    const rounds = Number(process.env.FX_AUTH_REFRESH_RACE_ROUNDS ?? "3");
    const seed = Number(process.env.FX_AUTH_REFRESH_RACE_SEED ?? String(Date.now() % 2_147_483_647));
    console.log(`shared login race: seed=${seed} rounds=${rounds}`);
    const random = seededRandom(seed);
    for (let round = 0; round < rounds; round += 1) {
      await expectOneSharedRefresh(`race-${round}`, 3, {
        answerDelayMs: () => Math.floor(random() * 80),
        issuerDelayMs: () => Math.floor(random() * 150),
      });
    }
  },
  SHARED_TIMEOUT * 4,
);

// FX_AUTH_REFRESH_STRESS sets how many processes share the login.
test(
  "many fx processes that get a 401 together share one refresh of their login",
  async () => {
    const count = Number(process.env.FX_AUTH_REFRESH_STRESS ?? "8");
    const started = Date.now();
    await expectOneSharedRefresh(`stress-${count}`, count);
    console.log(`shared login stress: ${count} processes in ${Date.now() - started} ms`);
  },
  SHARED_TIMEOUT * 4,
);

// The same rules for a Codex or Grok subscription login, which fx refreshes
// at OpenAI or xAI under its own lock.
for (const provider of ["codex", "grok"] as const) {
  test(
    `two fx processes on one ${provider} login that get a 401 together share one refresh`,
    () => expectOneSharedRefresh(`${provider}-together`, 2, { provider }),
    SHARED_TIMEOUT,
  );

  test(
    `a ${provider} fx whose token another fx replaced uses the subscription login another fx saved after a 401`,
    () =>
      inSharedLogin(`${provider}-replaced`, {}, async (world, hooks) => {
        hooks.hold = (_label, attempt) => {
          if (attempt === 0) world.replaceOutside();
        };
        const result = await spawnSharedAsk(world, "p1").done;
        expect(result.code, described(result)).toBe(0);
        expect(world.tokenRequests).toEqual([]);
        expect(tokensBy(world, "send")).toEqual({ p1: [0, 1] });
        expect(tokensBy(world, "accepted")).toEqual({ p1: [1] });
        expect(savedGeneration(world.home, provider)).toBe(1);
      }, provider),
    SHARED_TIMEOUT,
  );

  // A subscription login's refresh deadline is also a minute before
  // expires_at_ms (src/core/auth/subscription_session.zig expiry_skew_ms).
  test(
    `a ${provider} 401 rotates a login another fx saved once it is past its refresh deadline`,
    () =>
      inSharedLogin(`${provider}-past-deadline`, {}, async (world, hooks) => {
        hooks.hold = (_label, attempt) => {
          if (attempt === 0) world.replaceOutside(Date.now() + 30_000);
        };
        const result = await spawnSharedAsk(world, "p1").done;
        expect(result.code, described(result)).toBe(0);
        expect(world.tokenRequests).toEqual([refreshTokenFor(provider, 1)]);
        expect(tokensBy(world, "accepted")).toEqual({ p1: [2] });
        expect(savedGeneration(world.home, provider)).toBe(2);
      }, provider),
    SHARED_TIMEOUT,
  );

  test(
    `a ${provider} 401 uses a login another fx saved just before its refresh deadline`,
    () =>
      inSharedLogin(`${provider}-before-deadline`, {}, async (world, hooks) => {
        hooks.hold = (_label, attempt) => {
          if (attempt === 0) world.replaceOutside(Date.now() + 90_000);
        };
        const result = await spawnSharedAsk(world, "p1").done;
        expect(result.code, described(result)).toBe(0);
        expect(world.tokenRequests).toEqual([]);
        expect(tokensBy(world, "accepted")).toEqual({ p1: [1] });
      }, provider),
    SHARED_TIMEOUT,
  );

  test(
    `a lone ${provider} fx whose saved token is the rejected one refreshes it once after a 401`,
    () =>
      inSharedLogin(`${provider}-lone`, {}, async (world) => {
        world.revoke(0);
        const result = await spawnSharedAsk(world, "p1").done;
        expect(result.code, described(result)).toBe(0);
        expect(world.tokenRequests).toEqual([refreshTokenFor(provider, 0)]);
        expect(tokensBy(world, "send")).toEqual({ p1: [0, 1] });
        expect(tokensBy(world, "accepted")).toEqual({ p1: [1] });
        expect(savedGeneration(world.home, provider)).toBe(1);
      }, provider),
    SHARED_TIMEOUT,
  );

  test(
    `a refused ${provider} refresh of the rejected login retires it`,
    () =>
      inSharedLogin(`${provider}-refused`, { refuseAll: true }, async (world) => {
        world.revoke(0);
        const result = await spawnSharedAsk(world, "p1").done;
        expect(result.code, described(result)).not.toBe(0);
        expect(world.tokenRequests).toEqual([refreshTokenFor(provider, 0)]);
        expect(savedLoginGone(world.home, provider)).toBe(true);
      }, provider),
    SHARED_TIMEOUT,
  );

  test(
    `a ${provider} fx killed after it saved a refreshed login leaves it to the next fx, which refreshes nothing`,
    () =>
      inSharedLogin(`${provider}-killed-after-save`, {}, async (world, hooks) => {
        const bothSent = barrier(2);
        let markKilled = () => {};
        const killed = new Promise<void>((resolve) => {
          markKilled = resolve;
        });
        hooks.hold = async (label, attempt) => {
          if (attempt === 0) {
            await bothSent();
            if (label === "p2") await killed;
          } else if (label === "p1") {
            // p1's retry, sent after it saved the refreshed login, never gets an answer.
            await killed;
            return "drop";
          }
        };
        world.revoke(0);
        const p1 = spawnSharedAsk(world, "p1");
        const p2 = spawnSharedAsk(world, "p2");
        await waitUntil("p1's retry", () => world.events.some((e) => e.event === "send" && e.data.p === "p1" && e.data.tok === 1));
        expect(savedGeneration(world.home, provider)).toBe(1);
        p1.kill();
        world.noteKill("p1");
        await p1.done;
        markKilled();
        const result = await p2.done;
        expect(result.code, described(result)).toBe(0);
        expect(world.tokenRequests).toEqual([refreshTokenFor(provider, 0)]);
        expect(tokensBy(world, "accepted")).toEqual({ p2: [1] });
      }, provider),
    SHARED_TIMEOUT,
  );

  test(
    `${provider} fx processes that get a 401 together share one refresh however their requests interleave`,
    async () => {
      const rounds = Number(process.env.FX_AUTH_REFRESH_RACE_ROUNDS ?? "2");
      const seed = Number(process.env.FX_AUTH_REFRESH_RACE_SEED ?? String(Date.now() % 2_147_483_647));
      console.log(`shared ${provider} login race: seed=${seed} rounds=${rounds}`);
      const random = seededRandom(seed);
      for (let round = 0; round < rounds; round += 1) {
        await expectOneSharedRefresh(`${provider}-race-${round}`, 3, {
          provider,
          answerDelayMs: () => Math.floor(random() * 80),
          issuerDelayMs: () => Math.floor(random() * 150),
        });
      }
    },
    SHARED_TIMEOUT * 4,
  );

  test(
    `many fx processes on one ${provider} login that get a 401 together share one refresh`,
    async () => {
      const count = Number(process.env.FX_AUTH_REFRESH_STRESS ?? "6");
      const started = Date.now();
      await expectOneSharedRefresh(`${provider}-stress-${count}`, count, { provider });
      console.log(`shared ${provider} login stress: ${count} processes in ${Date.now() - started} ms`);
    },
    SHARED_TIMEOUT * 4,
  );
}

test(
  "a Codex refresh that keeps its refresh token still lets the next fx use the saved login",
  () =>
    inSharedLogin("codex-kept-refresh", { keepRefreshToken: true }, async (world, hooks) => {
      const bothSent = barrier(2);
      hooks.hold = async (_label, attempt) => {
        if (attempt === 0) await bothSent();
      };
      world.revoke(0);
      const results = await Promise.all(["p1", "p2"].map((label) => spawnSharedAsk(world, label).done));
      for (const result of results) expect(result.code, described(result)).toBe(0);
      expect(world.tokenRequests).toEqual([refreshTokenFor("codex", 0)]);
      expect(tokensBy(world, "accepted")).toEqual({ p1: [1], p2: [1] });
      expect(savedGeneration(world.home, "codex")).toBe(1);
    }, "codex"),
  SHARED_TIMEOUT,
);

// A listener whose accept queue is full drops new SYNs, so a connect to it
// stalls before anything is sent. The port is printed once the queue is full.
async function startStalledListener(): Promise<{ url: string; port: number; stop: () => void }> {
  const script = [
    "import socket, sys",
    "s = socket.socket()",
    "s.bind(('127.0.0.1', 0))",
    "s.listen(0)",
    "filler = socket.create_connection(s.getsockname())",
    "print(s.getsockname()[1], flush=True)",
    "sys.stdin.read()",
  ].join("\n");
  const proc = Bun.spawn(["python3", "-c", script], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
  afterTest.push(() => proc.kill("SIGKILL"));
  const { value } = await proc.stdout.getReader().read();
  const port = Number(new TextDecoder().decode(value).trim());
  return {
    url: `http://127.0.0.1:${port}`,
    port,
    stop: () => proc.kill("SIGKILL"),
  };
}

// Resolves once fx has a connect to `port` in SYN_SENT, read from the kernel table.
async function waitForSynSent(port: number, timeoutMs: number): Promise<void> {
  const hexPort = port.toString(16).toUpperCase().padStart(4, "0");
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const rows = readFileSync("/proc/net/tcp", "utf8").split("\n").slice(1);
    for (const row of rows) {
      const columns = row.trim().split(/\s+/);
      if (columns.length > 3 && columns[2].endsWith(`:${hexPort}`) && columns[3] === "02") return;
    }
    await Bun.sleep(10);
  }
  throw new Error(`fx never started a connect to port ${port}`);
}

test.skipIf(!existsSync("/proc/net/tcp"))(
  "Ctrl-C ends an ask whose login refresh is stalled before its send, and leaves the login as it was",
  async () => {
    const home = tempHome("fx-auth-refresh-stalled-connect-e2e-");
    const issuer = await startStalledListener();
    try {
      writeKeyedFxLogin(home, issuer.url);
      const before = fxLoginStoreSnapshot(home);
      const proc = bunSpawnFx(["ask", "--json", "--no-save", "hello"], {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
        env: fxChildEnv({
          HOME: home,
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_TEST_OAUTH_ISSUER_URL: issuer.url,
          NO_COLOR: "1",
        }),
      });
      try {
        await waitForSynSent(issuer.port, 10_000);
        const interruptedAt = Date.now();
        proc.kill("SIGINT");
        const exitCode = await proc.exited;
        const elapsedMs = Date.now() - interruptedAt;
        expect(exitCode).toBe(130);
        expect(elapsedMs).toBeLessThan(2_000);
        expect(fxLoginStoreSnapshot(home)).toEqual(before);
      } finally {
        if (proc.exitCode === null) proc.kill("SIGKILL");
      }
    } finally {
      issuer.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

const GOOGLE_PLAN_SCOPE = "https://www.googleapis.com/auth/generative-language.peruserquota";
const GOOGLE_PLAN_SUBJECT = "10769150350006150715113082367";

/** Saves a plan login whose access token has expired, so the next load refreshes it. */
function writeExpiredPlanLogin(home: string, provider: "codex" | "grok" | "google"): string {
  if (provider !== "google") {
    writeExpiredSubscriptionLogin(home, provider, subscriptionAccessToken(provider, "expired"));
    return subscriptionAuthPath(home, provider);
  }
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  // fx's DPoP key is the 32-byte P-256 scalar in base64url, which is the JWK `d` member.
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const dpopPrivateKey = privateKey.export({ format: "jwk" }).d;
  const nowS = Math.floor(Date.now() / 1000);
  const authPath = join(fxDir, "google-auth.json");
  const record = {
    schema_version: 1,
    active_account_sub: GOOGLE_PLAN_SUBJECT,
    accounts: {
      [GOOGLE_PLAN_SUBJECT]: {
        subject: GOOGLE_PLAN_SUBJECT,
        email: "user@example.com",
        client_id: "test-client-id",
        refresh_token: "1//refresh-token",
        refresh_token_expires_at_s: nowS + 7 * 86_400,
        access_token: "ya29.expired",
        access_token_expires_at_s: nowS - 10,
        dpop_private_key: dpopPrivateKey,
        granted_scopes: [GOOGLE_PLAN_SCOPE],
      },
    },
  };
  writeFileSync(authPath, JSON.stringify(record) + "\n", { mode: 0o600 });
  chmodSync(authPath, 0o600);
  return authPath;
}

// Each plan login's refresh endpoint is a stalled listener, so the connect never
// completes and the refresh stays before its send. Ctrl-C must end the ask at once.
const PRE_SEND_INTERRUPT_CASES: Array<{
  provider: "codex" | "grok" | "google";
  env: (tokenUrl: string) => Record<string, string>;
}> = [
  {
    provider: "codex",
    env: (tokenUrl) => ({ FX_PROVIDER: "codex", FX_MODEL: "gpt-5.4-mini", FX_TEST_CHATGPT_TOKEN_URL: tokenUrl }),
  },
  {
    provider: "grok",
    env: (tokenUrl) => ({ FX_PROVIDER: "grok", FX_MODEL: "grok-4.20", FX_TEST_GROK_TOKEN_URL: tokenUrl }),
  },
  {
    provider: "google",
    env: (tokenUrl) => ({
      FX_PROVIDER: "google",
      FX_MODEL: "gemini-4-hydrogen",
      GEMINI_API_KEY: "env-gemini-key",
      FX_TEST_GOOGLE_TOKEN_URL: tokenUrl,
      FX_TEST_GOOGLE_CLIENT_ID: "test-client-id",
      FX_TEST_GOOGLE_CLIENT_SECRET: "test-client-secret",
    }),
  },
];

for (const { provider, env } of PRE_SEND_INTERRUPT_CASES) {
  test.skipIf(!existsSync("/proc/net/tcp"))(
    `Ctrl-C ends a ${provider} ask whose expired login refresh is stalled before its send, leaves the login as it was, and logs no failed source`,
    async () => {
      const home = tempHome(`fx-auth-refresh-pre-send-${provider}-e2e-`);
      const tokenEndpoint = await startStalledListener();
      try {
        const authFile = writeExpiredPlanLogin(home, provider);
        const before = readFileSync(authFile);
        const tracePath = join(home, "trace.log");
        writeFileSync(tracePath, "");
        const proc = spawnInterruptibleAsk(home, {
          ...env(`${tokenEndpoint.url}/token`),
          FX_TRACE_LOG: tracePath,
        });
        try {
          await waitForSynSent(tokenEndpoint.port, 10_000);
          const interruptedAt = Date.now();
          proc.kill("SIGINT");
          const exitCode = await proc.exited;
          const elapsedMs = Date.now() - interruptedAt;
          const stderr = await new Response(proc.stderr).text();
          expect(exitCode, stderr).toBe(130);
          expect(elapsedMs).toBeLessThan(2_000);
          expect(readFileSync(authFile).equals(before)).toBe(true);
          expect(readFileSync(tracePath, "utf8")).not.toContain("provider source load failed");
        } finally {
          if (proc.exitCode === null) proc.kill("SIGKILL");
        }
      } finally {
        tokenEndpoint.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

/** `fx ask` with no terminal, ready for a Ctrl-C (SIGINT). */
function spawnInterruptibleAsk(home: string, env: Record<string, string>) {
  return bunSpawnFx(["ask", "--json", "--no-save", "hello"], {
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
    env: fxChildEnv({
      HOME: home,
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      NO_COLOR: "1",
      ...env,
    }),
  });
}

/** Resolves `hold` once the test calls the returned `release`. */
function heldUntil(): { hold: Promise<void>; release: () => void } {
  let release = () => {};
  const hold = new Promise<void>((resolve) => {
    release = resolve;
  });
  return { hold, release };
}

// A warm-up connect to a stalled gateway holds fx's exit for 500 ms and then
// leaves the connect behind (`pool_deinit result=abandoned_warm_flight`).
const WARM_UP_EXIT_WAIT_MS = 500;

test.skipIf(!existsSync("/proc/net/tcp"))(
  "Ctrl-C during an fx login refresh whose token request is stalled before its send ends the ask before the gateway warm-up",
  async () => {
    const home = tempHome("fx-auth-refresh-stalled-token-e2e-");
    const tokenEndpoint = await startStalledListener();
    const gateway = await startStalledListener();
    const issuer = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const issuerUrl = `http://127.0.0.1:${issuer.port}`;
        if (new URL(request.url).pathname !== "/.well-known/openid-configuration") {
          return new Response("not found", { status: 404 });
        }
        return Response.json({
          issuer: issuerUrl,
          device_authorization_endpoint: `${issuerUrl}/oauth/device`,
          token_endpoint: `${tokenEndpoint.url}/oauth/token`,
        });
      },
    });
    afterTest.push(() => issuer.stop(true));
    const tracePath = join(home, "trace.log");
    try {
      const issuerUrl = `http://127.0.0.1:${issuer.port}`;
      writeKeyedFxLogin(home, issuerUrl);
      const before = fxLoginStoreSnapshot(home);
      const proc = spawnInterruptibleAsk(home, {
        FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
        FX_TEST_GATEWAY_CHAT_URL: `${gateway.url}/v1/chat/completions`,
        FX_TRACE_LOG: tracePath,
      });
      try {
        await waitForSynSent(tokenEndpoint.port, 10_000);
        const interruptedAt = Date.now();
        proc.kill("SIGINT");
        const exitCode = await proc.exited;
        const elapsedMs = Date.now() - interruptedAt;
        expect(exitCode).toBe(130);
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).toContain("bounded termination cause=cancellation");
        expect(trace).not.toContain("abandoned_warm_flight");
        expect(elapsedMs).toBeLessThan(WARM_UP_EXIT_WAIT_MS);
        expect(fxLoginStoreSnapshot(home)).toEqual(before);
      } finally {
        if (proc.exitCode === null) proc.kill("SIGKILL");
      }
    } finally {
      issuer.stop(true);
      tokenEndpoint.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

// A saved Codex session resumed under an expired login refreshes that login
// before its first send. Ctrl-C must end that refresh at once, as it does for a
// fresh ask, and the saved login must stay as it was.
test.skipIf(!existsSync("/proc/net/tcp"))(
  "Ctrl-C ends an ask that resumes a saved Codex session whose expired login refresh is stalled before its send, and leaves the login as it was",
  async () => {
    const home = tempHome("fx-auth-refresh-resume-stalled-e2e-");
    const tokenEndpoint = await startStalledListener();
    const gateway = await startStalledListener();
    const codex = startFakeSubscription("codex", "unused-refreshed-access-token", async () => {});
    try {
      writeExpiredSubscriptionLogin(home, "codex", subscriptionAccessToken("codex", "fresh"), String(Date.now() + 3_600_000));
      // The session keeps the flags; the fake's FX_PROVIDER and FX_MODEL
      // apply to this run alone.
      const first = bunSpawnFx(["ask", "--json", "--provider", "codex", "--model", "gpt-5.4-mini", "hello"], {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
        env: fxChildEnv({
          HOME: home,
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
          ...codex.env,
        }),
      });
      const firstOut = await new Response(first.stdout).text();
      const firstErr = await new Response(first.stderr).text();
      expect(await first.exited, firstErr).toBe(0);
      const sessionId = /"session_id":"([^"]+)"/.exec(firstOut)?.[1];
      expect(sessionId, firstOut).toBeDefined();

      writeExpiredSubscriptionLogin(home, "codex", subscriptionAccessToken("codex", "expired"));
      const authFile = subscriptionAuthPath(home, "codex");
      const before = readFileSync(authFile);
      const proc = bunSpawnFx(["ask", "--json", "--resume", sessionId!, "hello"], {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
        env: fxChildEnv({
          HOME: home,
          FX_SOUND: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
          AI_GATEWAY_API_KEY: "test-gateway-key",
          FX_TEST_CHATGPT_TOKEN_URL: `${tokenEndpoint.url}/token`,
          FX_TEST_GATEWAY_CHAT_URL: `${gateway.url}/v1/chat/completions`,
        }),
      });
      try {
        await waitForSynSent(tokenEndpoint.port, 10_000);
        const interruptedAt = Date.now();
        proc.kill("SIGINT");
        const exitCode = await proc.exited;
        const elapsedMs = Date.now() - interruptedAt;
        const stderr = await new Response(proc.stderr).text();
        expect(exitCode, stderr).toBe(130);
        expect(elapsedMs).toBeLessThan(2_000);
        expect(readFileSync(authFile).equals(before)).toBe(true);
      } finally {
        if (proc.exitCode === null) proc.kill("SIGKILL");
      }
    } finally {
      codex.stop();
      tokenEndpoint.stop();
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

// xAI has retired the old refresh token by the time it answers, so the
// refresh must still ask userinfo for the account and save the new login.
test(
  "Ctrl-C after a Grok refresh starts to send lets it save the rotated login, then ends the ask",
  async () => {
    const home = tempHome("fx-auth-refresh-grok-sent-e2e-");
    const tokenSent = heldUntil();
    const interrupted = heldUntil();
    const fake = startFakeSubscription("grok", subscriptionAccessToken("grok", "fresh"), async () => {
      tokenSent.release();
      await interrupted.hold;
    });
    writeExpiredSubscriptionLogin(home, "grok", subscriptionAccessToken("grok", "stale"));
    // Unused: keeps fx away from the real gateway.
    const gateway = startFakeGateway([]);
    try {
      const proc = spawnInterruptibleAsk(home, {
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        ...fake.env,
      });
      try {
        await tokenSent.hold;
        proc.kill("SIGINT");
        interrupted.release();
        expect(await proc.exited).toBe(130);
        expect(fake.tokenRequests).toHaveLength(1);
        expect(fake.userinfoRequests).toHaveLength(1);
        expect(fake.modelRequests).toEqual([]);
        const saved = JSON.parse(readFileSync(subscriptionAuthPath(home, "grok"), "utf8"));
        expect(saved.refresh_token).toBe("grok-refresh-next");
      } finally {
        if (proc.exitCode === null) proc.kill("SIGKILL");
      }
    } finally {
      gateway.stop();
      fake.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "Ctrl-C after an fx login refresh starts to send saves the rotated login and ends the ask before the gateway warm-up",
  async () => {
    const home = tempHome("fx-auth-refresh-fx-login-sent-e2e-");
    const tokenSent = heldUntil();
    const interrupted = heldUntil();
    const oauth = startFakeOAuth([ISSUER_A_ACCESS_TOKEN], "", async () => {
      tokenSent.release();
      await interrupted.hold;
    });
    const gateway = await startStalledListener();
    const tracePath = join(home, "trace.log");
    try {
      writeFxLogin(home, oauth.issuerUrl);
      const proc = spawnInterruptibleAsk(home, {
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
        FX_TEST_GATEWAY_CHAT_URL: `${gateway.url}/v1/chat/completions`,
        FX_TRACE_LOG: tracePath,
      });
      try {
        await tokenSent.hold;
        const interruptedAt = Date.now();
        proc.kill("SIGINT");
        interrupted.release();
        const exitCode = await proc.exited;
        const elapsedMs = Date.now() - interruptedAt;
        expect(exitCode).toBe(130);
        const saved = storedFxLogin(home)!;
        expect(saved.refresh_token).toBe("rotated-refresh-token");
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).not.toContain("abandoned_warm_flight");
        expect(elapsedMs).toBeLessThan(WARM_UP_EXIT_WAIT_MS);
        const stderr = await new Response(proc.stderr).text();
        for (const token of ["rotated-refresh-token", ISSUER_A_ACCESS_TOKEN, "seeded-refresh-token"]) {
          expect(trace).not.toContain(token);
          expect(stderr).not.toContain(token);
        }
      } finally {
        if (proc.exitCode === null) proc.kill("SIGKILL");
      }
    } finally {
      gateway.stop();
      oauth.stop();
      rmSync(home, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

// The saved expiry is any JSON integer. The smallest i64 used to overflow
// when fx subtracted its one-minute margin, and abort every command.
for (const provider of ["codex", "grok"] as const) {
  test(
    `status reads an out-of-range saved ${provider} expiry as expired`,
    async () => {
      const home = tempHome(`fx-auth-expiry-range-${provider}-e2e-`);
      const fake = startFakeSubscription(provider, subscriptionAccessToken(provider, "fresh"), async () => {});
      writeExpiredSubscriptionLogin(home, provider, subscriptionAccessToken(provider, "stale"), "-9223372036854775808");
      const authPath = subscriptionAuthPath(home, provider);
      const seeded = readFileSync(authPath, "utf8");
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        ...fake.env,
      };

      try {
        const status = await runFx(["status", "--json"], { env, timeoutMs: TIMEOUT });
        expect(
          status.code,
          `signal: ${status.signal}\nstdout: ${status.stdout}\nstderr: ${status.stderr}`,
        ).toBe(0);
        expect(JSON.parse(status.stdout).auth_expired).toBe(true);
        expect(fake.tokenRequests).toEqual([]);
        expect(readFileSync(authPath, "utf8")).toBe(seeded);
      } finally {
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

// A refresh reply that rotates the refresh token but gives a lifetime fx
// can't use is a malformed reply: fx keeps the login with the rotated token,
// the only one the issuer still takes, and the next ask refreshes with it
// (src/core/auth/plan.zig afterFailedRefresh). fx used to free the rotated
// token twice here. The Codex access token carries no exp claim, so a reply
// without expires_in leaves Codex no lifetime either.
const unusableLifetimes = (["codex", "grok"] as const).flatMap((provider) => [
  { provider, lifetime: "an overflowing", extra: ',"expires_in":9223372036854775807' },
  { provider, lifetime: "no", extra: "" },
  { provider, lifetime: "a zero", extra: ',"expires_in":0' },
  { provider, lifetime: "a negative", extra: ',"expires_in":-1' },
  { provider, lifetime: "a string", extra: ',"expires_in":"3600"' },
]);
for (const { provider, lifetime, extra } of unusableLifetimes) {
  test(
    `a ${provider} refresh that rotates the token with ${lifetime} lifetime keeps the login with the rotated token`,
    async () => {
      const home = tempHome(`fx-auth-refresh-lifetime-${provider}-e2e-`);
      const fresh = subscriptionAccessToken(provider, "fresh");
      const reply = `{"access_token":${JSON.stringify(fresh)},"refresh_token":"${provider}-refresh-next"${extra}}`;
      const fake = startFakeSubscription(provider, fresh, async () => {}, undefined, reply);
      writeExpiredSubscriptionLogin(home, provider, subscriptionAccessToken(provider, "stale"));
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);

      try {
        const result = await runFx(["ask", "--json", "--no-save", "refresh first"], {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            ...fake.env,
          },
          timeoutMs: TIMEOUT,
        });
        expect(
          { code: result.code, signal: result.signal },
          `stdout: ${result.stdout}\nstderr: ${result.stderr}`,
        ).toEqual({ code: 1, signal: null });
        expect(result.stderr).not.toContain("panic");
        expect(fake.tokenRequests).toHaveLength(1);
        expect(fake.modelRequests).toEqual([]);
        expect(gateway.requests).toHaveLength(0);
        expect(existsSync(subscriptionAuthPath(home, provider))).toBe(true);
        expect(JSON.parse(result.stdout).error).toBe("CredentialTemporarilyUnavailable");
        const kept = JSON.parse(readFileSync(subscriptionAuthPath(home, provider), "utf8"));
        expect(kept.refresh_token).toBe(`${provider}-refresh-next`);
        expect(kept.access_token).toBe(subscriptionAccessToken(provider, "stale"));

        // The next ask refreshes with the rotated token and answers.
        const next = startFakeSubscription(provider, fresh, async () => {});
        try {
          const second = await runFx(["ask", "--json", "--no-save", "refresh again"], {
            env: subscriptionEnv(home, gateway, next.env),
            timeoutMs: TIMEOUT,
          });
          expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
          expect(JSON.parse(second.stdout).output).toContain("SUBSCRIPTION_ASK_DONE");
          expect(next.tokenBodies).toHaveLength(1);
          // Codex sends the refresh as JSON, Grok as a form.
          expect(next.tokenBodies[0]).toContain(provider === "codex"
            ? `"refresh_token":"codex-refresh-next"`
            : "refresh_token=grok-refresh-next");
        } finally {
          next.stop();
        }
      } finally {
        gateway.stop();
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

/** A loopback URL that nothing listens on, as an offline endpoint looks. */
function deadEndpointUrl(path: string): string {
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") });
  const port = server.port;
  server.stop(true);
  return `http://127.0.0.1:${port}${path}`;
}

function subscriptionEnv(home: string, gateway: { baseUrl: string; chatUrl: string }, fakeEnv: Record<string, string>) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    ...fakeEnv,
  };
}

// xAI rotates the refresh token and then its user-info endpoint fails for a
// moment. The rotated token is the only one xAI still takes, so fx keeps the
// Grok login with it and says the refresh failed for now; the next ask
// refreshes with it and answers (src/core/auth/plan.zig afterFailedRefresh).
for (const failure of ["answers 503", "is offline"] as const) {
  test(
    `a Grok login whose user info ${failure} after xAI rotated the token stays signed in and the next ask answers`,
    async () => {
      const home = tempHome("fx-auth-refresh-grok-userinfo-e2e-");
      const stale = subscriptionAccessToken("grok", "stale");
      const fresh = subscriptionAccessToken("grok", "fresh");
      let userinfoDown = true;
      const fake = startFakeSubscription("grok", fresh, async () => {}, undefined, undefined, undefined, () =>
        userinfoDown ? new Response("service unavailable", { status: 503 }) : undefined);
      writeExpiredSubscriptionLogin(home, "grok", stale);
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);
      const env = subscriptionEnv(home, gateway, fake.env);
      const firstEnv = failure === "is offline"
        ? { ...env, FX_TEST_GROK_USERINFO_URL: deadEndpointUrl("/userinfo") }
        : env;

      const first = await runFx(["ask", "--json", "--no-save", "first"], { env: firstEnv, timeoutMs: TIMEOUT });
      const described = `stdout: ${first.stdout}\nstderr: ${first.stderr}`;
      expect({ code: first.code, signal: first.signal }, described).toEqual({ code: 1, signal: null });
      expect(JSON.parse(first.stdout).error, described).toBe("CredentialTemporarilyUnavailable");
      expect(`${first.stdout}${first.stderr}`.toLowerCase(), described).not.toContain("sign in");
      expect(fake.tokenRequests).toHaveLength(1);
      expect(fake.modelRequests).toEqual([]);
      const kept = JSON.parse(readFileSync(subscriptionAuthPath(home, "grok"), "utf8"));
      expect(kept.refresh_token).toBe("grok-refresh-next");
      expect(kept.access_token).toBe(stale);

      const status = await runFx(["status", "--json"], { env, timeoutMs: TIMEOUT });
      expect(status.code, `stdout: ${status.stdout}\nstderr: ${status.stderr}`).toBe(0);
      expect(JSON.parse(status.stdout)).toMatchObject({ auth: "Grok subscription", auth_refreshable: true });

      userinfoDown = false;
      const second = await runFx(["ask", "--json", "--no-save", "second"], { env, timeoutMs: TIMEOUT });
      expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
      expect(JSON.parse(second.stdout).output).toContain("SUBSCRIPTION_ASK_DONE");
      expect(fake.tokenBodies).toHaveLength(2);
      expect(fake.tokenBodies[1]).toContain("refresh_token=grok-refresh-next");
      expect(fake.modelRequests).toHaveLength(1);
      expect(fake.modelRequests[0]).toContain(fresh);
    },
    TIMEOUT,
  );
}

// A refresh answered with a redirect is a failed request: fx does not follow
// it or read its invalid_grant, and keeps the login. So is one answered with
// a 429 or a 5xx, often a proxy's or a CDN's page: fx keeps the login and
// says the refresh failed for now. The same body in a 400 from the token
// endpoint itself retires the login.
const refreshRefusals = [
  ...([301, 302, 303, 307, 308, 429, 502] as const).flatMap((status) => [
    { provider: "codex", status, keeps: true } as const,
    { provider: "grok", status, keeps: true } as const,
  ]),
  { provider: "codex", status: 400, keeps: false },
  { provider: "grok", status: 400, keeps: false },
] as const;
for (const { provider, status, keeps } of refreshRefusals) {
  test(
    `a ${provider} refresh answered ${status} with invalid_grant ${keeps ? "keeps" : "retires"} the login`,
    async () => {
      const home = tempHome(`fx-auth-refresh-refusal-${provider}-${status}-e2e-`);
      const fake = startFakeSubscription(
        provider,
        subscriptionAccessToken(provider, "fresh"),
        async () => {},
        undefined,
        '{"error":"invalid_grant"}',
        status,
      );
      writeExpiredSubscriptionLogin(home, provider, subscriptionAccessToken(provider, "stale"));
      const authPath = subscriptionAuthPath(home, provider);
      const seeded = readFileSync(authPath, "utf8");
      const tracePath = join(home, "trace.log");
      writeFileSync(tracePath, "");
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);

      try {
        const result = await runFx(["ask", "--json", "--no-save", "refresh first"], {
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TRACE_LOG: tracePath,
            ...fake.env,
          },
          timeoutMs: TIMEOUT,
        });
        expect(
          { code: result.code, signal: result.signal },
          `stdout: ${result.stdout}\nstderr: ${result.stderr}`,
        ).toEqual({ code: 1, signal: null });
        expect(fake.tokenRequests).toHaveLength(1);
        expect(fake.modelRequests).toEqual([]);
        expect(gateway.requests).toHaveLength(0);
        const trace = readFileSync(tracePath, "utf8");
        // Both decide through src/core/auth/plan.zig, whose trace names the plan.
        if (keeps) {
          expect(readFileSync(authPath, "utf8")).toBe(seeded);
          const answer = status < 400 ? "redirected" : "rejected";
          expect(trace).toContain(`refresh request ${answer} status=${status}`);
          expect(trace).not.toContain("saved_login=clear");
          expect(JSON.parse(result.stdout).error).toBe("CredentialTemporarilyUnavailable");
        } else {
          expect(existsSync(authPath)).toBe(false);
          expect(trace).toContain("saved_login=clear");
        }
      } finally {
        gateway.stop();
        fake.stop();
        rmSync(home, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

// A captive portal or a proxy can answer the fx login's token request with
// JSON that holds no tokens. That is no refusal, so fx keeps the login, says
// the refresh failed for now, and the next ask refreshes and answers.
test(
  "an fx login refresh answered with JSON without token fields keeps the login and the next ask answers",
  async () => {
    const home = tempHome("fx-auth-refresh-portal-json-e2e-");
    let portal = true;
    const oauth = startFakeOAuth([ISSUER_A_ACCESS_TOKEN], "", undefined, [], () =>
      portal ? Response.json({ status: "ok", portal: "https://login.example" }) : undefined);
    writeFxLogin(home, oauth.issuerUrl);
    const saved = JSON.parse(readFileSync(join(home, ".fx", "auth.json"), "utf8"));
    const gateway = startFakeGateway([fakeGatewayFinalText("FX_LOGIN_KEPT_ANSWER")]);
    const env = {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };

    const first = await runFx(["ask", "--json", "--no-save", "first"], { env, timeoutMs: TIMEOUT });
    const described = `stdout: ${first.stdout}\nstderr: ${first.stderr}`;
    expect({ code: first.code, signal: first.signal }, described).toEqual({ code: 1, signal: null });
    expect(JSON.parse(first.stdout).error, described).toBe("CredentialTemporarilyUnavailable");
    expect(`${first.stdout}${first.stderr}`.toLowerCase(), described).not.toContain("sign in");
    expect(gateway.requests).toHaveLength(0);
    // fx moved the login into the login store, with its tokens as saved.
    expect(storedFxLogin(home)).toMatchObject({
      access_token: saved.access_token,
      refresh_token: saved.refresh_token,
      expires_at_ms: saved.expires_at_ms,
      team_id: saved.team_id,
    });

    const status = await runFx(["status", "--json"], { env, timeoutMs: TIMEOUT });
    expect(status.code, `stdout: ${status.stdout}\nstderr: ${status.stderr}`).toBe(0);
    expect(JSON.parse(status.stdout)).toMatchObject({ auth: "fx login", auth_refreshable: true });

    portal = false;
    const second = await runFx(["ask", "--json", "--no-save", "second"], { env, timeoutMs: TIMEOUT });
    expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
    expect(JSON.parse(second.stdout).output).toContain("FX_LOGIN_KEPT_ANSWER");
    expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ISSUER_A_ACCESS_TOKEN}`);
    const tokenRequests = oauth.requests.filter((request) => request.path === "/oauth/token");
    expect(tokenRequests).toHaveLength(2);
    for (const request of tokenRequests) expect(request.body).toContain("refresh_token=seeded-refresh-token");
  },
  TIMEOUT,
);

// The fx login's issuer rotates the refresh token on every refresh. A reply
// that rotates it with a lifetime fx can't use keeps the login with the
// rotated token, the only one the issuer still takes, and the next ask
// refreshes with it (src/core/auth/plan.zig afterFailedRefresh).
const fxLoginUnusableLifetimes = [
  { lifetime: "no", extra: "" },
  { lifetime: "a null", extra: ',"expires_in":null' },
  { lifetime: "an overflowing", extra: ',"expires_in":9223372036854775807' },
  { lifetime: "a string", extra: ',"expires_in":"3600"' },
] as const;
for (const { lifetime, extra } of fxLoginUnusableLifetimes) {
  test(
    `an fx login refresh that rotates the token with ${lifetime} lifetime keeps the login with the rotated token and the next ask answers`,
    async () => {
      const home = tempHome("fx-auth-refresh-fx-login-lifetime-e2e-");
      let unusable = true;
      const reply = `{"access_token":"fx-unused-access","refresh_token":"fx-rotated-refresh","scope":"openid offline_access use:ai-gateway","token_type":"Bearer"${extra}}`;
      const oauth = startFakeOAuth([ISSUER_A_ACCESS_TOKEN], "", undefined, [], () => {
        if (!unusable) return undefined;
        unusable = false;
        return new Response(reply, { headers: { "content-type": "application/json" } });
      });
      writeFxLogin(home, oauth.issuerUrl);
      const gateway = startFakeGateway([fakeGatewayFinalText("FX_LOGIN_ROTATED_ANSWER")]);
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_TEST_OAUTH_ISSUER_URL: oauth.issuerUrl,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      };

      const first = await runFx(["ask", "--json", "--no-save", "first"], { env, timeoutMs: TIMEOUT });
      const described = `stdout: ${first.stdout}\nstderr: ${first.stderr}`;
      expect({ code: first.code, signal: first.signal }, described).toEqual({ code: 1, signal: null });
      expect(JSON.parse(first.stdout).error, described).toBe("CredentialTemporarilyUnavailable");
      expect(gateway.requests).toHaveLength(0);
      const kept = storedFxLogin(home)!;
      expect(kept.refresh_token).toBe("fx-rotated-refresh");
      expect(kept.access_token).toBe("expired-access-token");

      const second = await runFx(["ask", "--json", "--no-save", "second"], { env, timeoutMs: TIMEOUT });
      expect(second.code, `stdout: ${second.stdout}\nstderr: ${second.stderr}`).toBe(0);
      expect(JSON.parse(second.stdout).output).toContain("FX_LOGIN_ROTATED_ANSWER");
      expect(gateway.requests[0].headers.get("authorization")).toBe(`Bearer ${ISSUER_A_ACCESS_TOKEN}`);
      const tokenRequests = oauth.requests.filter((request) => request.path === "/oauth/token");
      expect(tokenRequests).toHaveLength(2);
      expect(tokenRequests[1].body).toContain("refresh_token=fx-rotated-refresh");
    },
    TIMEOUT,
  );
}

// The same rule for the fx login, whose refresh first reads the issuer's
// discovery document. Discovery never answers an OAuth error, so a 429 or a
// 5xx there that quotes invalid_grant used to say the login was refused.
const fxLoginRefusals = [
  { endpoint: "discovery", status: 429, keeps: true },
  { endpoint: "discovery", status: 502, keeps: true },
  { endpoint: "token", status: 429, keeps: true },
  { endpoint: "token", status: 502, keeps: true },
  { endpoint: "token", status: 400, keeps: false },
] as const;
for (const { endpoint, status, keeps } of fxLoginRefusals) {
  test(
    `an fx login refresh whose ${endpoint} endpoint answers ${status} with invalid_grant ${keeps ? "keeps" : "retires"} the login`,
    async () => {
      const home = tempHome(`fx-auth-refresh-fx-login-refusal-${endpoint}-${status}-e2e-`);
      const paths: string[] = [];
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          const issuerUrl = `http://127.0.0.1:${issuer.port}`;
          const path = new URL(request.url).pathname;
          paths.push(path);
          const refusal = Response.json({ error: "invalid_grant" }, { status });
          if (path === "/.well-known/openid-configuration") {
            if (endpoint === "discovery") return refusal;
            return Response.json({
              issuer: issuerUrl,
              device_authorization_endpoint: `${issuerUrl}/oauth/device`,
              token_endpoint: `${issuerUrl}/oauth/token`,
            });
          }
          if (path === "/oauth/token") return refusal;
          return new Response("not found", { status: 404 });
        },
      });
      afterTest.push(() => issuer.stop(true));
      const issuerUrl = `http://127.0.0.1:${issuer.port}`;
      writeKeyedFxLogin(home, issuerUrl);
      const seeded = JSON.stringify(fxLoginStoreSnapshot(home));
      const tracePath = join(home, "trace.log");
      writeFileSync(tracePath, "");
      // Unused: keeps fx away from the real gateway.
      const gateway = startFakeGateway([]);

      const result = await runFx(["ask", "--json", "--no-save", "refresh first"], {
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TRACE_LOG: tracePath,
        },
        timeoutMs: TIMEOUT,
      });
      expect(
        { code: result.code, signal: result.signal },
        `stdout: ${result.stdout}\nstderr: ${result.stderr}`,
      ).toEqual({ code: 1, signal: null });
      expect(paths).toEqual(
        endpoint === "discovery"
          ? ["/.well-known/openid-configuration"]
          : ["/.well-known/openid-configuration", "/oauth/token"],
      );
      expect(gateway.requests).toHaveLength(0);
      const trace = readFileSync(tracePath, "utf8");
      // The fx login decides through src/core/auth/plan.zig, whose trace names the plan.
      if (keeps) {
        expect(JSON.stringify(fxLoginStoreSnapshot(home))).toBe(seeded);
        expect(trace).not.toContain("retiring terminal");
        expect(trace).not.toContain("saved_login=clear");
        expect(JSON.parse(result.stdout).error).toBe("CredentialTemporarilyUnavailable");
      } else {
        expect(anyFxLoginStored(home)).toBe(false);
        expect(trace).toContain("saved_login=clear");
      }
    },
    TIMEOUT,
  );
}

// A hook that holds its caller until the test ends, and says when it started.
function holdForever() {
  const reached = Promise.withResolvers<void>();
  return {
    reached: reached.promise,
    hook: async () => {
      reached.resolve();
      await new Promise<void>(() => {});
    },
  };
}

// Sends one token request that `reached` says the server holds, then stops
// the server: the held reply must end, and the client must see the
// connection close rather than an answer.
async function expectStopEndsHeldReply(
  server: { heldReplyCount(): number; stop(): void },
  url: string,
  reached: Promise<void>,
) {
  let stopped = false;
  try {
    const call = fetch(url, { method: "POST", body: "grant_type=refresh_token&refresh_token=held" }).then(
      (response) => ({ status: response.status }),
      (error: Error) => ({ error: error.name }),
    );
    await reached;
    expect(server.heldReplyCount()).toBe(1);
    server.stop();
    stopped = true;
    expect(server.heldReplyCount()).toBe(0);
    const outcome = await call;
    expect(outcome).not.toHaveProperty("status");
    expect(outcome).toHaveProperty("error");
  } finally {
    if (!stopped) server.stop();
  }
}

test("the fake OAuth issuer's stop ends a token reply its hook still holds", async () => {
  const held = holdForever();
  const issuer = startFakeOAuth(["held-access"], "", held.hook);
  await expectStopEndsHeldReply(issuer, `${issuer.issuerUrl}/oauth/token`, held.reached);
});

test("the fake subscription server's stop ends a token reply its hook still holds", async () => {
  const held = holdForever();
  const subscription = startFakeSubscription("grok", "held-access", held.hook);
  await expectStopEndsHeldReply(subscription, subscription.env.FX_TEST_GROK_TOKEN_URL!, held.reached);
});

test("the shared-login issuer's stop ends a token reply its beforeAnswer hook still holds", async () => {
  const held = holdForever();
  const home = tempHome("fx-held-shared-login-");
  try {
    const world = startSharedLoginWorld({ home, issuer: { beforeAnswer: held.hook } });
    await expectStopEndsHeldReply(world, `${world.issuerUrl}/oauth/token`, held.reached);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("the shared-login world's stop ends an fx login model reply its hold still holds on the gateway", async () => {
  const held = holdForever();
  const home = tempHome("fx-held-shared-login-gateway-");
  try {
    const world = startSharedLoginWorld({ home, hold: held.hook });
    await expectStopEndsHeldReply(world, world.gateway.chatUrl, held.reached);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

test("the cleanup after each test runs every step, newest first, also when steps throw, and throws the first error", () => {
  const ran: string[] = [];
  afterTest.push(() => ran.push("first"));
  afterTest.push(() => {
    ran.push("throws second");
    throw new Error("the second cleanup to fail");
  });
  afterTest.push(() => {
    ran.push("throws first");
    throw new Error("the first cleanup to fail");
  });
  afterTest.push(() => ran.push("last"));
  expect(() => runAfterTest()).toThrow("the first cleanup to fail");
  expect(ran).toEqual(["last", "throws first", "throws second", "first"]);
  expect(afterTest).toEqual([]);
});

// A world whose last start step throws stops what it started, so a test that
// catches the throw leaves no server running. A child process starts the
// world: a server still running keeps it from exiting by itself, so the test
// runs out of time, and the cleanup after it kills the child.
test("a shared-login world whose login write fails stops its issuer and gateway", async () => {
  const dir = tempHome("fx-shared-world-start-");
  // A file where the home should be, so writing the login under it throws.
  const home = join(dir, "not-a-folder");
  writeFileSync(home, "");
  const script = `
    import { startSharedLoginWorld } from ${JSON.stringify(join(import.meta.dir, "shared-login-fakes.ts"))};
    try {
      startSharedLoginWorld({ home: ${JSON.stringify(home)} });
      console.log("started");
    } catch {
      console.log("threw");
    }
  `;
  const child = Bun.spawn([process.execPath, "-e", script], { stdout: "pipe", stderr: "inherit" });
  afterTest.push(() => child.kill());
  const exitCode = await child.exited;
  expect({ out: (await new Response(child.stdout).text()).trim(), exit: child.signalCode ?? exitCode }).toEqual({ out: "threw", exit: 0 });
}, TIMEOUT);

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function pick<T>(rng: () => number, items: readonly T[]): T {
  return items[Math.floor(rng() * items.length)]!;
}

function allGatewayBearers(
  gateway: ReturnType<typeof startSharedDynamicFakeGateway>,
  extra: string[],
): string[] {
  const buckets = [
    ...gateway.requests,
    ...gateway.titleRequests,
    ...gateway.classifierRequests,
    ...gateway.confirmationRequests,
    ...gateway.evaluationRequests,
    ...gateway.modelRequests,
  ];
  return [...buckets.map((req) => bearer(req.headers)), ...extra].filter((tok) => tok.length > 0);
}

describe("legacy auth.json concurrent second-process swaps", () => {
  type AtomicWriteSpec = { path: string; bytes: Uint8Array; mode?: number };

  const SWAP_SCRIPT = [
    'import { chmodSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";',
    'import { dirname } from "node:path";',
    'const items = JSON.parse(readFileSync(0, "utf8"));',
    "for (let i = 0; i < items.length; i += 1) {",
    "  const { path, b64, mode } = items[i];",
    "  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });",
    "  const staged = `${path}.swap.${process.pid}.${i}`;",
    '  writeFileSync(staged, Buffer.from(b64, "base64"), { mode });',
    "  chmodSync(staged, mode);",
    "  renameSync(staged, path);",
    "}",
  ].join("\n");

  function isolatedHome(): string {
    const home = createIsolatedTestHome();
    afterTest.push(() => cleanupIsolatedTestHome(home));
    return home;
  }

  function jsonBytes(value: unknown): Uint8Array {
    return Buffer.from(`${JSON.stringify(value)}\n`, "utf8");
  }

  function legacyRecord(
    issuerUrl: string,
    overrides: {
      accessToken?: string;
      refreshToken?: string;
      teamId?: string;
      teamSlug?: string;
      expiresAtMs?: number;
      fxAccount?: string;
    } = {},
  ): Record<string, unknown> {
    const teamId = overrides.teamId ?? "team1";
    return {
      version: 1,
      issuer: issuerUrl,
      client_id: "test-client",
      access_token: overrides.accessToken ?? "tok_a1",
      refresh_token: overrides.refreshToken ?? "rt_a1",
      expires_at_ms: overrides.expiresAtMs ?? Date.now() + 3_600_000,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: teamId,
      team_slug: overrides.teamSlug ?? `${teamId}-slug`,
      ...(overrides.fxAccount !== undefined ? { fx_account: overrides.fxAccount } : {}),
    };
  }

  function writePrivateBytes(path: string, bytes: Uint8Array, mode = 0o600): void {
    mkdirSync(join(path, ".."), { recursive: true, mode: 0o700 });
    writeFileSync(path, bytes, { mode });
    chmodSync(path, mode);
  }

  function writeUnlearnedEntry(home: string, oldRecordAccount?: string): void {
    const fxDir = join(home, ".fx");
    mkdirSync(join(fxDir, "credentials"), { recursive: true, mode: 0o700 });
    mkdirSync(join(fxDir, "logins"), { recursive: true, mode: 0o700 });
    writePrivateBytes(
      join(fxDir, "logins", "team1.json"),
      jsonBytes({
        version: 2,
        team_id: "team1",
        team_slug: "team1-slug",
        credential: OLD_RECORD_CREDENTIAL,
        ...(oldRecordAccount !== undefined ? { old_record_account: oldRecordAccount } : {}),
      }),
    );
    writePrivateBytes(
      join(fxDir, "logins.json"),
      jsonBytes({ version: 2, last: "team1", keys: ["team1"] }),
    );
  }

  // Spawns a separate runtime process to replace each target file atomically
  // via write, chmod, and rename before the caller releases the 401 response.
  async function spawnAtomicWrites(writes: AtomicWriteSpec[]): Promise<void> {
    const payload = JSON.stringify(
      writes.map((w) => ({
        path: w.path,
        b64: Buffer.from(w.bytes).toString("base64"),
        mode: w.mode ?? 0o600,
      })),
    );
    const child = Bun.spawn([process.execPath, "-e", SWAP_SCRIPT], {
      stdin: Buffer.from(payload, "utf8"),
      stdout: "ignore",
      stderr: "pipe",
    });
    let exited = false;
    afterTest.push(() => {
      if (!exited) child.kill();
    });
    const [exitCode, stderrText] = await Promise.all([
      child.exited,
      new Response(child.stderr).text(),
    ]);
    exited = true;
    if (child.signalCode !== null || exitCode !== 0) {
      throw new Error(`swap writer failed (code=${exitCode}, signal=${child.signalCode}): ${stderrText}`);
    }
  }

  function tokenJson(accessToken: string, refreshToken: string): Response {
    return Response.json({
      access_token: accessToken,
      refresh_token: refreshToken,
      expires_in: 3600,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
    });
  }

  function startSwapIssuer(options: { withUserinfo: boolean }) {
    const refreshTokens: string[] = [];
    const userinfoTokens: string[] = [];
    let issuer!: ReturnType<typeof startSharedFakeIssuer>;
    issuer = startFakeIssuer({
      refresh(count) {
        const body = issuer.refreshes[count - 1]?.body ?? "";
        const rt = new URLSearchParams(body).get("refresh_token") ?? "";
        refreshTokens.push(rt);
        if (rt.startsWith("rt_b")) return tokenJson("tok_b_refreshed", "rt_b_refreshed");
        if (rt === "rt_sib") return tokenJson("tok_sib2", "rt_sib2");
        return tokenJson("tok_a2", "rt_a2");
      },
      ...(options.withUserinfo
        ? {
            userinfo(token) {
              userinfoTokens.push(token);
              if (token === "tok_a1" || token === "tok_a2") return "acctA";
              if (token.startsWith("tok_b")) return "acctB";
              return null;
            },
          }
        : {}),
    });
    return { issuer, refreshTokens, userinfoTokens };
  }

  function swapEnv(
    home: string,
    issuerUrl: string,
    gateway: ReturnType<typeof startSharedDynamicFakeGateway>,
  ): Record<string, string | undefined> {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_SOUND: "0",
      FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };
  }

  function tryParseJson(path: string): Record<string, unknown> | null {
    if (!existsSync(path)) return null;
    try {
      const parsed = JSON.parse(readFileSync(path, "utf8"));
      return parsed && typeof parsed === "object" ? (parsed as Record<string, unknown>) : null;
    } catch {
      return null;
    }
  }

  function malformedPayloads(issuerUrl: string): Array<{
    name: string;
    bytes: Uint8Array;
    mode: number;
    validJson: boolean;
  }> {
    const future = Date.now() + 3_600_000;
    return [
      { name: "truncated", bytes: Buffer.from('{"version":1,"access_token":"tok_a1"', "utf8"), mode: 0o600, validJson: false },
      { name: "empty", bytes: Buffer.alloc(0), mode: 0o600, validJson: false },
      {
        name: "wrong_types",
        bytes: jsonBytes({ version: "1", issuer: 123, access_token: null, refresh_token: [], expires_at_ms: "soon", team_id: {} }),
        mode: 0o600,
        validJson: false,
      },
      { name: "missing_fields", bytes: jsonBytes({ version: 1, issuer: issuerUrl }), mode: 0o600, validJson: false },
      { name: "nul_byte", bytes: Buffer.from('{"version":1,"access_token":"tok_a1\x00"}\n', "utf8"), mode: 0o600, validJson: false },
      { name: "invalid_utf8", bytes: Buffer.from([0x7b, 0x22, 0x61, 0xff, 0xfe, 0x22, 0x3a, 0x31, 0x7d]), mode: 0o600, validJson: false },
      { name: "mode_0644", bytes: jsonBytes(legacyRecord(issuerUrl)), mode: 0o644, validJson: true },
      { name: "trailing_garbage", bytes: Buffer.from(`${JSON.stringify(legacyRecord(issuerUrl))}trailing\n`, "utf8"), mode: 0o600, validJson: false },
      {
        name: "duplicate_keys",
        bytes: Buffer.from(
          `{"version":1,"issuer":${JSON.stringify(issuerUrl)},"client_id":"test-client","access_token":"tok_a1","access_token":"tok_dup2","refresh_token":"rt_a1","expires_at_ms":${future},"scope":"openid offline_access use:ai-gateway","token_type":"Bearer","team_id":"team1"}\n`,
          "utf8",
        ),
        mode: 0o600,
        validJson: false,
      },
    ];
  }

  test("unlearned auth.json swapped by a second process during a 401 is rejected without replay or deletion", async () => {
    const home = isolatedHome();
    const recordPath = authPath(home);
    const { issuer, refreshTokens } = startSwapIssuer({ withUserinfo: false });
    writePrivateBytes(recordPath, jsonBytes(legacyRecord(issuer.issuerUrl)));

    let swapped = false;
    const extraBearers: string[] = [];
    const gateway = startDynamicFakeGateway(
      async () => {
        const sent = bearer(gateway.requests.at(-1)!.headers);
        if (!swapped && sent === "tok_a1") {
          swapped = true;
          await spawnAtomicWrites([
            {
              path: recordPath,
              bytes: jsonBytes(legacyRecord(issuer.issuerUrl, { accessToken: "tok_b1", refreshToken: "rt_b1", teamId: "team1" })),
            },
          ]);
          return unauthorized();
        }
        return fakeGatewayFinalText("UNEXPECTED_REPLY");
      },
      {
        usage: (_url, req) => {
          const tok = bearer(req.headers);
          if (tok) extraBearers.push(tok);
          return null;
        },
      },
    );

    const result = await runFx(["ask", "--json", "--no-save", "hello"], {
      cwd: home,
      env: swapEnv(home, issuer.issuerUrl, gateway),
      timeoutMs: TIMEOUT,
    });
    const diag = `code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
    expect(swapped, diag).toBe(true);
    expect(result.signal, diag).toBeNull();
    expect(result.code, diag).not.toBe(0);
    expect(allGatewayBearers(gateway, extraBearers).filter((t) => t.startsWith("tok_b")), diag).toEqual([]);
    expect(refreshTokens.filter((t) => t.startsWith("rt_b")), diag).toEqual([]);
    expect(existsSync(recordPath), diag).toBe(true);
    expect(tryParseJson(recordPath)?.access_token, diag).toBe("tok_b1");
  }, TIMEOUT);

  for (const writeOldRecordAccount of [false, true]) {
    const label = writeOldRecordAccount ? "with old_record_account and fx_account" : "without account fields";
    test(`unlearned logins/team1.json entry swapped by a second process (${label}) fails closed`, async () => {
      const home = isolatedHome();
      const recordPath = authPath(home);
      const entryFile = join(home, ".fx", "logins", "team1.json");
      const { issuer, refreshTokens } = startSwapIssuer({ withUserinfo: false });
      writePrivateBytes(recordPath, jsonBytes(legacyRecord(issuer.issuerUrl)));
      writeUnlearnedEntry(home);

      let swapped = false;
      const extraBearers: string[] = [];
      const gateway = startDynamicFakeGateway(
        async () => {
          const sent = bearer(gateway.requests.at(-1)!.headers);
          if (!swapped && sent === "tok_a1") {
            swapped = true;
            const writes: AtomicWriteSpec[] = [
              {
                path: recordPath,
                bytes: jsonBytes(
                  legacyRecord(issuer.issuerUrl, {
                    accessToken: "tok_b1",
                    refreshToken: "rt_b1",
                    teamId: "team2",
                    ...(writeOldRecordAccount ? { fxAccount: "acctB" } : {}),
                  }),
                ),
              },
            ];
            if (writeOldRecordAccount) {
              writes.push({
                path: entryFile,
                bytes: jsonBytes({
                  version: 2,
                  team_id: "team1",
                  team_slug: "team1-slug",
                  credential: OLD_RECORD_CREDENTIAL,
                  old_record_account: "acctB",
                }),
              });
            }
            await spawnAtomicWrites(writes);
            return unauthorized();
          }
          return fakeGatewayFinalText("UNEXPECTED_REPLY");
        },
        {
          usage: (_url, req) => {
            const tok = bearer(req.headers);
            if (tok) extraBearers.push(tok);
            return null;
          },
        },
      );

      const result = await runFx(["ask", "--json", "--no-save", "hello"], {
        cwd: home,
        env: swapEnv(home, issuer.issuerUrl, gateway),
        timeoutMs: TIMEOUT,
      });
      const diag = `ora=${writeOldRecordAccount} code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
      expect(swapped, diag).toBe(true);
      expect(result.signal, diag).toBeNull();
      expect(result.code, diag).not.toBe(0);
      expect(allGatewayBearers(gateway, extraBearers).filter((t) => t.startsWith("tok_b")), diag).toEqual([]);
      expect(refreshTokens.filter((t) => t.startsWith("rt_b")), diag).toEqual([]);
      expect(existsSync(recordPath), diag).toBe(true);
      expect(tryParseJson(recordPath)?.access_token, diag).toBe("tok_b1");
    }, TIMEOUT);
  }

  test("normal legacy auth.json without fx_account refreshes and succeeds when userinfo is omitted", async () => {
    const home = isolatedHome();
    const recordPath = authPath(home);
    const { issuer, refreshTokens } = startSwapIssuer({ withUserinfo: false });
    writePrivateBytes(recordPath, jsonBytes(legacyRecord(issuer.issuerUrl)));

    const gateway = startDynamicFakeGateway(() => {
      const sent = bearer(gateway.requests.at(-1)!.headers);
      if (sent === "tok_a1") return unauthorized();
      if (sent === "tok_a2") return fakeGatewayFinalText("LEGACY_REFRESH_OK");
      return fakeGatewayFinalText("UNEXPECTED_REPLY");
    });

    const result = await runFx(["ask", "--json", "--no-save", "hello"], {
      cwd: home,
      env: swapEnv(home, issuer.issuerUrl, gateway),
      timeoutMs: TIMEOUT,
    });
    const diag = `code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
    expect(result.signal, diag).toBeNull();
    expect(result.code, diag).toBe(0);
    expect(JSON.parse(result.stdout).output, diag).toContain("LEGACY_REFRESH_OK");
    expect(gateway.requests.map((r) => bearer(r.headers)), diag).toEqual(["tok_a1", "tok_a2"]);
    expect(refreshTokens, diag).toEqual(["rt_a1"]);
    expect(existsSync(recordPath), diag).toBe(true);
    expect(statSync(recordPath).mode & 0o777, diag).toBe(0o600);
    const saved = tryParseJson(recordPath);
    expect(saved?.access_token, diag).toBe("tok_a2");
    expect(saved?.refresh_token, diag).toBe("rt_a2");
  }, TIMEOUT);

  test("spliced refresh token on learned auth.json is re-verified before sending or stamping fx_account", async () => {
    const home = isolatedHome();
    const recordPath = authPath(home);
    const { issuer } = startSwapIssuer({ withUserinfo: true });
    writePrivateBytes(
      recordPath,
      jsonBytes(legacyRecord(issuer.issuerUrl, { fxAccount: "acctA" })),
    );

    let swapped = false;
    const extraBearers: string[] = [];
    const gateway = startDynamicFakeGateway(
      async () => {
        const sent = bearer(gateway.requests.at(-1)!.headers);
        if (!swapped && sent === "tok_a1") {
          swapped = true;
          await spawnAtomicWrites([
            {
              path: recordPath,
              bytes: jsonBytes(
                legacyRecord(issuer.issuerUrl, {
                  accessToken: "tok_a1",
                  refreshToken: "rt_b1",
                  teamId: "team1",
                }),
              ),
            },
          ]);
          return unauthorized();
        }
        return fakeGatewayFinalText("UNEXPECTED_REPLY");
      },
      {
        usage: (_url, req) => {
          const tok = bearer(req.headers);
          if (tok) extraBearers.push(tok);
          return null;
        },
      },
    );

    const result = await runFx(["ask", "--json", "--no-save", "hello"], {
      cwd: home,
      env: swapEnv(home, issuer.issuerUrl, gateway),
      timeoutMs: TIMEOUT,
    });
    const diag = `code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
    expect(swapped, diag).toBe(true);
    expect(result.signal, diag).toBeNull();
    expect(result.code, diag).not.toBe(0);
    expect(allGatewayBearers(gateway, extraBearers).filter((t) => t.startsWith("tok_b")), diag).toEqual([]);
    expect(existsSync(recordPath), diag).toBe(true);
    const saved = tryParseJson(recordPath);
    if (saved && typeof saved.access_token === "string" && saved.access_token.startsWith("tok_b")) {
      expect(saved.fx_account, diag).not.toBe("acctA");
    }
  }, TIMEOUT);

  test("fixed-seed randomized malformed records and concurrent second-process swaps preserve safety invariants", async () => {
    const SEED = 20261224;
    const ITERATIONS = 30;
    const rng = mulberry32(SEED);
    const kinds = [
      "malformed_seed",
      "unlearned_plain",
      "unlearned_entry",
      "unlearned_entry_with_ora",
      "learned_spliced_rt",
      "corrupt_rewrite",
      "normal_refresh_no_swap",
    ] as const;
    type Kind = (typeof kinds)[number];
    const seenKinds = new Set<Kind>();

    for (let i = 0; i < ITERATIONS; i += 1) {
      const kind: Kind = i < kinds.length ? kinds[i]! : pick(rng, kinds);
      seenKinds.add(kind);
      const swapTeam = pick(rng, ["team1", "team2"] as const);
      const swapFresh = rng() < 0.5;
      const refreshOnlySwap = rng() < 0.5;
      const withUserinfo = rng() < 0.5;
      const hasSibling = kind === "malformed_seed" && rng() < 0.5;
      const useStatus = kind === "malformed_seed" && rng() < 0.5;

      const home = createIsolatedTestHome();
      const recordPath = authPath(home);
      const { issuer, refreshTokens, userinfoTokens } = startSwapIssuer({ withUserinfo });
      const extraBearers: string[] = [];
      let swapped = false;
      let userinfoBeforeSwap = 0;
      let siblingCredPath: string | null = null;
      let expectsValidAuthKept = true;
      let payloadName = "none";

      const payloads = malformedPayloads(issuer.issuerUrl);
      const chosenPayload = pick(rng, payloads);
      const swapExpiresAtMs = swapFresh ? Date.now() + 3_600_000 : Date.now() - 60_000;

      const gateway = startDynamicFakeGateway(
        async () => {
          const sent = bearer(gateway.requests.at(-1)!.headers);
          if (kind === "malformed_seed") {
            return fakeGatewayFinalText("SEED_OK");
          }
          if (!swapped && sent === "tok_a1") {
            swapped = true;
            userinfoBeforeSwap = userinfoTokens.length;
            if (kind === "unlearned_plain") {
              await spawnAtomicWrites([
                {
                  path: recordPath,
                  bytes: jsonBytes(
                    legacyRecord(issuer.issuerUrl, {
                      accessToken: refreshOnlySwap ? "tok_a1" : "tok_b1",
                      refreshToken: "rt_b1",
                      teamId: swapTeam,
                      expiresAtMs: swapExpiresAtMs,
                    }),
                  ),
                },
              ]);
            } else if (kind === "unlearned_entry" || kind === "unlearned_entry_with_ora") {
              const withOra = kind === "unlearned_entry_with_ora";
              const writes: AtomicWriteSpec[] = [
                {
                  path: recordPath,
                  bytes: jsonBytes(
                    legacyRecord(issuer.issuerUrl, {
                      accessToken: refreshOnlySwap ? "tok_a1" : "tok_b1",
                      refreshToken: "rt_b1",
                      teamId: swapTeam,
                      expiresAtMs: swapExpiresAtMs,
                      ...(withOra ? { fxAccount: "acctB" } : {}),
                    }),
                  ),
                },
              ];
              if (withOra) {
                writes.push({
                  path: join(home, ".fx", "logins", "team1.json"),
                  bytes: jsonBytes({
                    version: 2,
                    team_id: "team1",
                    team_slug: "team1-slug",
                    credential: OLD_RECORD_CREDENTIAL,
                    old_record_account: "acctB",
                  }),
                });
              }
              await spawnAtomicWrites(writes);
            } else if (kind === "learned_spliced_rt") {
              await spawnAtomicWrites([
                {
                  path: recordPath,
                  bytes: jsonBytes(
                    legacyRecord(issuer.issuerUrl, {
                      accessToken: "tok_a1",
                      refreshToken: "rt_b1",
                      teamId: swapTeam,
                      expiresAtMs: swapExpiresAtMs,
                    }),
                  ),
                },
              ]);
            } else if (kind === "corrupt_rewrite") {
              payloadName = chosenPayload.name;
              expectsValidAuthKept = chosenPayload.validJson;
              await spawnAtomicWrites([
                { path: recordPath, bytes: chosenPayload.bytes, mode: chosenPayload.mode },
              ]);
            }
            return unauthorized();
          }
          if (sent === "tok_a2") return fakeGatewayFinalText("REFRESH_OK");
          if (sent === "tok_sib" || sent === "tok_a1") return fakeGatewayFinalText("OK");
          return fakeGatewayFinalText("UNEXPECTED_OTHER");
        },
        {
          usage: (_url, req) => {
            const tok = bearer(req.headers);
            if (tok) extraBearers.push(tok);
            return null;
          },
        },
      );

      try {
        if (kind === "malformed_seed") {
          payloadName = chosenPayload.name;
          expectsValidAuthKept = chosenPayload.validJson;
          if (hasSibling) {
            const key = signInKeyedFxLogin(home, {
              issuer: issuer.issuerUrl,
              client_id: "test-client",
              access_token: "tok_sib",
              refresh_token: "rt_sib",
              expires_at_ms: Date.now() + 3_600_000,
              scope: "openid offline_access use:ai-gateway",
              token_type: "Bearer",
              team_id: "team_sib",
              team_slug: "team-sib-slug",
              account_id: "acct_sib",
            });
            siblingCredPath = fxLoginCredentialPath(home, key);
          }
          writePrivateBytes(recordPath, chosenPayload.bytes, chosenPayload.mode);
        } else {
          writePrivateBytes(
            recordPath,
            jsonBytes(
              legacyRecord(issuer.issuerUrl, {
                ...(kind === "learned_spliced_rt" ? { fxAccount: "acctA" } : {}),
              }),
            ),
          );
          if (kind === "unlearned_entry" || kind === "unlearned_entry_with_ora") {
            writeUnlearnedEntry(home);
          }
        }

        const args = useStatus ? ["status", "--json"] : ["ask", "--json", "--no-save", "hello"];
        const result = await runFx(args, {
          cwd: home,
          env: swapEnv(home, issuer.issuerUrl, gateway),
          timeoutMs: 15_000,
        });
        const diag =
          `seed=${SEED} iter=${i} kind=${kind} team=${swapTeam} fresh=${swapFresh} ` +
          `rtOnly=${refreshOnlySwap} userinfo=${withUserinfo} payload=${payloadName} ` +
          `sibling=${hasSibling} status=${useStatus} code=${result.code} signal=${result.signal} ` +
          `timedOut=${result.timedOut}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;

        expect(result.timedOut, diag).toBe(false);
        expect(result.signal, diag).toBeNull();
        expect(result.stderr, diag).not.toContain("panic:");
        expect(result.stderr, diag).not.toContain("reached unreachable");

        expect(allGatewayBearers(gateway, extraBearers).filter((t) => t.startsWith("tok_b")), diag).toEqual([]);

        const stayedUnlearned =
          kind === "unlearned_plain" ||
          ((kind === "unlearned_entry" || kind === "unlearned_entry_with_ora") && userinfoBeforeSwap === 0);
        if (stayedUnlearned) {
          expect(refreshTokens.filter((t) => t.startsWith("rt_b")), diag).toEqual([]);
        }

        const saved = tryParseJson(recordPath);
        if (saved && typeof saved.access_token === "string" && saved.access_token.startsWith("tok_b")) {
          expect(saved.fx_account, diag).not.toBe("acctA");
        }

        if (expectsValidAuthKept) {
          expect(existsSync(recordPath), diag).toBe(true);
        }
        if (siblingCredPath !== null) {
          expect(existsSync(siblingCredPath), diag).toBe(true);
        }

        if (kind === "normal_refresh_no_swap") {
          expect(result.code, diag).toBe(0);
          expect(gateway.requests.map((r) => bearer(r.headers)), diag).toContain("tok_a2");
          expect(statSync(recordPath).mode & 0o777, diag).toBe(0o600);
          expect(saved?.access_token, diag).toBe("tok_a2");
        }
      } finally {
        gateway.stop();
        issuer.stop();
        cleanupIsolatedTestHome(home);
      }
    }

    expect(seenKinds.size).toBe(kinds.length);
  }, 60_000);
});

describe("fx login failure never falls back to stored API key", () => {
  function writeStoredApiKey(home: string, value: string): void {
    const fxDir = join(home, ".fx");
    mkdirSync(fxDir, { recursive: true, mode: 0o700 });
    chmodSync(fxDir, 0o700);
    const keyPath = join(fxDir, "api-key");
    writeFileSync(keyPath, value, { mode: 0o600 });
    chmodSync(keyPath, 0o600);
  }

  function seedExpiredV2Login(home: string, issuerUrl: string): string {
    return signInKeyedFxLogin(home, {
      issuer: issuerUrl,
      client_id: "test-client",
      access_token: "expired-access-token",
      refresh_token: "seeded-refresh-token",
      expires_at_ms: Date.now() - 60_000,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: "team_1",
      team_slug: "example-team",
      account_id: "acctA",
    });
  }

  function askEnv(
    home: string,
    gateway: ReturnType<typeof startSharedDynamicFakeGateway>,
    issuerUrl?: string,
  ): Record<string, string | undefined> {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_SOUND: "0",
      ...(issuerUrl ? { FX_TEST_OAUTH_ISSUER_URL: issuerUrl } : {}),
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    };
  }

  for (const format of ["v2", "legacy"] as const) {
    test(`expired ${format} fx login rejected with 400 invalid_grant stops without using stored API key`, async () => {
      const home = createIsolatedTestHome();
      const canary = `STORED_KEY_CANARY_400_${format}`;
      const usageBearers: string[] = [];
      const issuer = startFakeIssuer({
        refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }),
      });
      const gateway = startDynamicFakeGateway(
        () => fakeGatewayFinalText("UNEXPECTED_STORED_KEY_REPLY"),
        {
          usage: (_url, req) => {
            const tok = bearer(req.headers);
            if (tok) usageBearers.push(tok);
            return null;
          },
        },
      );
      try {
        if (format === "v2") {
          seedExpiredV2Login(home, issuer.issuerUrl);
        } else {
          writeFxLogin(home, issuer.issuerUrl);
        }
        writeStoredApiKey(home, canary);

        const result = await runFx(["ask", "--json", "--no-save", "hello"], {
          cwd: home,
          env: askEnv(home, gateway, issuer.issuerUrl),
          timeoutMs: TIMEOUT,
        });
        const diag = `format=${format} code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
        expect(result.signal, diag).toBeNull();
        expect(result.code, diag).toBe(1);
        expect(allGatewayBearers(gateway, usageBearers), diag).toEqual([]);
        expect(JSON.parse(result.stdout).error, diag).toBe("MissingCredentials");
        expect(`${result.stdout}\n${result.stderr}`, diag).toContain("fx login");
        expect(result.stdout, diag).not.toContain(canary);
        expect(result.stderr, diag).not.toContain(canary);
      } finally {
        gateway.stop();
        issuer.stop();
        cleanupIsolatedTestHome(home);
      }
    }, TIMEOUT);
  }

  test("expired v2 fx login with 500 from issuer stops without using stored API key", async () => {
    const home = createIsolatedTestHome();
    const canary = "STORED_KEY_CANARY_500";
    const usageBearers: string[] = [];
    const issuer = startFakeIssuer({
      refresh: () => new Response("upstream error", { status: 500 }),
    });
    const gateway = startDynamicFakeGateway(
      () => fakeGatewayFinalText("UNEXPECTED_STORED_KEY_REPLY"),
      {
        usage: (_url, req) => {
          const tok = bearer(req.headers);
          if (tok) usageBearers.push(tok);
          return null;
        },
      },
    );
    try {
      seedExpiredV2Login(home, issuer.issuerUrl);
      writeStoredApiKey(home, canary);

      const jsonResult = await runFx(["ask", "--json", "--no-save", "hello"], {
        cwd: home,
        env: askEnv(home, gateway, issuer.issuerUrl),
        timeoutMs: TIMEOUT,
      });
      const jsonDiag = `code=${jsonResult.code} signal=${jsonResult.signal}\nstdout: ${jsonResult.stdout}\nstderr: ${jsonResult.stderr}`;
      expect(jsonResult.signal, jsonDiag).toBeNull();
      expect(jsonResult.code, jsonDiag).toBe(1);
      expect(allGatewayBearers(gateway, usageBearers), jsonDiag).toEqual([]);
      expect(JSON.parse(jsonResult.stdout).error, jsonDiag).toBe("CredentialTemporarilyUnavailable");
      expect(anyFxLoginStored(home), jsonDiag).toBe(true);
      expect(jsonResult.stdout, jsonDiag).not.toContain(canary);
      expect(jsonResult.stderr, jsonDiag).not.toContain(canary);

      const textResult = await runFx(["ask", "--no-save", "hello"], {
        cwd: home,
        env: askEnv(home, gateway, issuer.issuerUrl),
        timeoutMs: TIMEOUT,
      });
      const textDiag = `code=${textResult.code} signal=${textResult.signal}\nstdout: ${textResult.stdout}\nstderr: ${textResult.stderr}`;
      expect(textResult.signal, textDiag).toBeNull();
      expect(textResult.code, textDiag).toBe(1);
      expect(allGatewayBearers(gateway, usageBearers), textDiag).toEqual([]);
      expect(textResult.stderr, textDiag).toContain("Credential refresh is temporarily unavailable");
      expect(textResult.stdout, textDiag).not.toContain(canary);
      expect(textResult.stderr, textDiag).not.toContain(canary);
    } finally {
      gateway.stop();
      issuer.stop();
      cleanupIsolatedTestHome(home);
    }
  }, TIMEOUT);

  test("explicit credential_source stored_key succeeds when fx login is broken", async () => {
    const home = createIsolatedTestHome();
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("EXPLICIT_STORED_KEY_OK"));
    try {
      writeStoredApiKey(home, "STORED_KEY_EXPLICIT_OK");
      writeFileSync(join(home, ".fx", "auth.json"), "{not json", { mode: 0o600 });
      chmodSync(join(home, ".fx", "auth.json"), 0o600);
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ credential_source: "stored_key" }), { mode: 0o600 });

      const result = await runFx(["ask", "--json", "--no-save", "hello"], {
        cwd: home,
        env: askEnv(home, gateway),
        timeoutMs: TIMEOUT,
      });
      const diag = `code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
      expect(result.signal, diag).toBeNull();
      expect(result.code, diag).toBe(0);
      expect(JSON.parse(result.stdout).output, diag).toContain("EXPLICIT_STORED_KEY_OK");
      expect(gateway.requests.map((req) => bearer(req.headers)), diag).toContain("STORED_KEY_EXPLICIT_OK");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, TIMEOUT);

  test("absent fx login still uses stored API key", async () => {
    const home = createIsolatedTestHome();
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("ABSENT_FX_LOGIN_OK"));
    try {
      writeStoredApiKey(home, "STORED_KEY_ABSENT_OK");

      const result = await runFx(["ask", "--json", "--no-save", "hello"], {
        cwd: home,
        env: askEnv(home, gateway),
        timeoutMs: TIMEOUT,
      });
      const diag = `code=${result.code} signal=${result.signal}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
      expect(result.signal, diag).toBeNull();
      expect(result.code, diag).toBe(0);
      expect(JSON.parse(result.stdout).output, diag).toContain("ABSENT_FX_LOGIN_OK");
      expect(gateway.requests.map((req) => bearer(req.headers)), diag).toContain("STORED_KEY_ABSENT_OK");
    } finally {
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, TIMEOUT);

  test("fixed-seed randomized failing fx login states never fall back to stored API key", async () => {
    const SEED = 20261225;
    const ITERATIONS = 20;
    const rng = mulberry32(SEED);
    const kinds = [
      "expired_400_invalid_grant",
      "expired_500",
      "expired_401",
      "corrupt_auth_json",
      "unsupported_logins_json",
      "corrupt_login_entry",
      "corrupt_credential_json",
      "mode_0644_credential_json",
      "mode_0644_auth_json",
    ] as const;
    type Kind = (typeof kinds)[number];
    const seenKinds = new Set<Kind>();

    for (let i = 0; i < ITERATIONS; i += 1) {
      const kind: Kind = i < kinds.length ? kinds[i]! : pick(rng, kinds);
      seenKinds.add(kind);
      const home = createIsolatedTestHome();
      const canary = `STORED_KEY_CANARY_${i}`;
      const usageBearers: string[] = [];
      const issuer = startFakeIssuer({
        refresh: () => {
          if (kind === "expired_400_invalid_grant") {
            return Response.json({ error: "invalid_grant" }, { status: 400 });
          }
          if (kind === "expired_401") {
            return Response.json({ error: "unauthorized_client" }, { status: 401 });
          }
          return new Response("upstream error", { status: 500 });
        },
      });
      const gateway = startDynamicFakeGateway(
        () => fakeGatewayFinalText("UNEXPECTED_STORED_KEY_REPLY"),
        {
          usage: (_url, req) => {
            const tok = bearer(req.headers);
            if (tok) usageBearers.push(tok);
            return null;
          },
        },
      );

      try {
        writeStoredApiKey(home, canary);
        const fxDir = join(home, ".fx");
        switch (kind) {
          case "expired_400_invalid_grant":
          case "expired_500":
          case "expired_401":
            seedExpiredV2Login(home, issuer.issuerUrl);
            break;
          case "corrupt_auth_json":
            writeFileSync(join(fxDir, "auth.json"), "{not json", { mode: 0o600 });
            chmodSync(join(fxDir, "auth.json"), 0o600);
            break;
          case "unsupported_logins_json":
            seedExpiredV2Login(home, issuer.issuerUrl);
            writeFileSync(
              join(fxDir, "logins.json"),
              JSON.stringify({ version: 99, last: "acctA.team_1", keys: ["acctA.team_1"] }) + "\n",
              { mode: 0o600 },
            );
            chmodSync(join(fxDir, "logins.json"), 0o600);
            break;
          case "corrupt_login_entry": {
            const key = seedExpiredV2Login(home, issuer.issuerUrl);
            const entryPath = join(fxDir, "logins", `${key}.json`);
            writeFileSync(entryPath, "{not json", { mode: 0o600 });
            chmodSync(entryPath, 0o600);
            break;
          }
          case "corrupt_credential_json": {
            seedExpiredV2Login(home, issuer.issuerUrl);
            const credPath = join(fxDir, "credentials", "acctA.json");
            writeFileSync(credPath, "{not json", { mode: 0o600 });
            chmodSync(credPath, 0o600);
            break;
          }
          case "mode_0644_credential_json": {
            seedExpiredV2Login(home, issuer.issuerUrl);
            chmodSync(join(fxDir, "credentials", "acctA.json"), 0o644);
            break;
          }
          case "mode_0644_auth_json":
            writeFxLogin(home, issuer.issuerUrl, Date.now() + 3_600_000);
            chmodSync(join(fxDir, "auth.json"), 0o644);
            break;
        }

        const result = await runFx(["ask", "--json", "--no-save", "hello"], {
          cwd: home,
          env: askEnv(home, gateway, issuer.issuerUrl),
          timeoutMs: 15_000,
        });
        const diag =
          `seed=${SEED} iter=${i} kind=${kind} code=${result.code} signal=${result.signal} ` +
          `timedOut=${result.timedOut}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
        expect(result.timedOut, diag).toBe(false);
        expect(result.signal, diag).toBeNull();
        expect(result.stderr, diag).not.toContain("panic:");
        expect(result.stderr, diag).not.toContain("reached unreachable");
        expect(result.code, diag).not.toBe(0);
        expect(
          allGatewayBearers(gateway, usageBearers).filter((tok) => tok.startsWith("STORED_KEY_CANARY_")),
          diag,
        ).toEqual([]);
        expect(result.stdout, diag).not.toContain("STORED_KEY_CANARY_");
        expect(result.stderr, diag).not.toContain("STORED_KEY_CANARY_");
      } finally {
        gateway.stop();
        issuer.stop();
        cleanupIsolatedTestHome(home);
      }
    }

    expect(seenKinds.size).toBe(kinds.length);
  }, 60_000);
});

describe("OAuth sign-in URL safety", () => {


  function loginEnv(home: string, issuerUrl: string) {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_SOUND: "0",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
    };
  }

  function startHostileOAuthServers() {
    let forbiddenHits = 0;
    const forbidden = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch() {
        forbiddenHits += 1;
        return Response.json({ error: "access_denied" }, { status: 400 });
      },
    });
    afterTest.push(() => forbidden.stop(true));

    let mode: {
      discovery?: (issuerUrl: string, forbiddenUrl: string) => Record<string, unknown>;
      device?: (issuerUrl: string) => Record<string, unknown>;
    } = {};
    let tokenHits = 0;
    const issuer = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const issuerUrl = `http://127.0.0.1:${issuer.port}`;
        const forbiddenUrl = `http://127.0.0.1:${forbidden.port}`;
        const path = new URL(request.url).pathname;
        if (path === "/.well-known/openid-configuration") {
          const body = mode.discovery
            ? mode.discovery(issuerUrl, forbiddenUrl)
            : {
                issuer: issuerUrl,
                device_authorization_endpoint: `${issuerUrl}/oauth/device`,
                token_endpoint: `${forbiddenUrl}/oauth/token`,
              };
          return Response.json(body);
        }
        if (path === "/oauth/device") {
          const body = mode.device
            ? mode.device(issuerUrl)
            : {
                device_code: "dev-code",
                user_code: "ABCD-EFGH",
                verification_uri: `${issuerUrl}/verify`,
                expires_in: 60,
                interval: 1,
              };
          return Response.json(body);
        }
        if (path === "/oauth/token") {
          tokenHits += 1;
          return Response.json({ error: "access_denied" }, { status: 400 });
        }
        return new Response("not found", { status: 404 });
      },
    });
    afterTest.push(() => issuer.stop(true));

    return {
      issuerUrl: `http://127.0.0.1:${issuer.port}`,
      forbiddenUrl: `http://127.0.0.1:${forbidden.port}`,
      setMode(next: typeof mode) {
        mode = next;
        forbiddenHits = 0;
        tokenHits = 0;
      },
      hits: () => ({ forbiddenHits, tokenHits }),
    };
  }

  test("fx login rejects invalid OAuth sign-in URLs and control bytes without printing or polling", async () => {
    const servers = startHostileOAuthServers();
    const cases: Array<{
      label: string;
      needle: string;
      discovery?: (issuerUrl: string, forbiddenUrl: string) => Record<string, unknown>;
      device?: (issuerUrl: string) => Record<string, unknown>;
    }> = [
      {
        label: "file verification_uri",
        needle: "file:///tmp/probe",
        device: () => ({
          device_code: "d",
          user_code: "ABCD-EFGH",
          verification_uri: "file:///tmp/probe",
          expires_in: 60,
          interval: 1,
        }),
      },
      {
        label: "flag-like verification_uri",
        needle: "-xFLAG",
        device: () => ({
          device_code: "d",
          user_code: "ABCD-EFGH",
          verification_uri: "-xFLAG",
          expires_in: 60,
          interval: 1,
        }),
      },
      {
        label: "control sequence in verification_uri",
        needle: "dGVzdA==",
        device: (issuerUrl) => ({
          device_code: "d",
          user_code: "ABCD-EFGH",
          verification_uri: `${issuerUrl}/verify\x1b]52;c;dGVzdA==\x07`,
          expires_in: 60,
          interval: 1,
        }),
      },
      {
        label: "control sequence in user_code",
        needle: "AB\x1b[31mCD",
        device: (issuerUrl) => ({
          device_code: "d",
          user_code: "AB\x1b[31mCD",
          verification_uri: `${issuerUrl}/verify`,
          expires_in: 60,
          interval: 1,
        }),
      },
      {
        label: "non-loopback http token_endpoint",
        needle: "example.invalid",
        discovery: (issuerUrl) => ({
          issuer: issuerUrl,
          device_authorization_endpoint: `${issuerUrl}/oauth/device`,
          token_endpoint: "http://example.invalid/tok",
        }),
      },
      {
        label: "userinfo in verification_uri_complete",
        needle: "user:pass@example.invalid",
        device: (issuerUrl) => ({
          device_code: "d",
          user_code: "ABCD-EFGH",
          verification_uri: `${issuerUrl}/verify`,
          verification_uri_complete: "https://user:pass@example.invalid/verify",
          expires_in: 60,
          interval: 1,
        }),
      },
    ];

    for (const row of cases) {
      const home = createIsolatedTestHome();
      try {
        servers.setMode({ discovery: row.discovery, device: row.device });
        const result = await runFx(["login", "vercel"], {
          env: loginEnv(home, servers.issuerUrl),
          timeoutMs: 10_000,
        });
        const output = `${result.stdout}${result.stderr}`;
        const diag = `${row.label}: code=${result.code} signal=${result.signal} timedOut=${result.timedOut} hits=${JSON.stringify(servers.hits())}\nstdout=${JSON.stringify(result.stdout)}\nstderr=${JSON.stringify(result.stderr)}`;
        expect(result.timedOut, diag).toBe(false);
        expect(result.signal, diag).toBeNull();
        expect(result.code, diag).not.toBe(0);
        expect(output, diag).not.toContain(row.needle);
        expect(output, diag).not.toContain("\x1b");
        expect(output, diag).not.toContain("\x07");
        expect(servers.hits().forbiddenHits, diag).toBe(0);
        expect(servers.hits().tokenHits, diag).toBe(0);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    }

    // Valid loopback device response still prints cleanly and proceeds to token polling.
    const validHome = createIsolatedTestHome();
    try {
      servers.setMode({
        discovery: (issuerUrl) => ({
          issuer: issuerUrl,
          device_authorization_endpoint: `${issuerUrl}/oauth/device`,
          token_endpoint: `${issuerUrl}/oauth/token`,
        }),
      });
      const valid = await runFx(["login", "vercel"], {
        env: loginEnv(validHome, servers.issuerUrl),
        timeoutMs: 10_000,
      });
      expect(valid.timedOut).toBe(false);
      expect(valid.stdout).toContain(`Open ${servers.issuerUrl}/verify\nCode: ABCD-EFGH\n`);
      expect(servers.hits().tokenHits).toBe(1);
    } finally {
      cleanupIsolatedTestHome(validHome);
    }
  }, 60_000);

  test("fx login handles randomized hostile OAuth URLs and user codes safely (seed 20261225)", async () => {
    const SEED = 20261225;
    const ITERATIONS = 20;
    const rng = mulberry32(SEED);
    const servers = startHostileOAuthServers();
    const port = new URL(servers.forbiddenUrl).port;

    const hostileUrls = [
      "file:///tmp/probe-rand",
      "javascript:alert(1)",
      "data:text/plain,probe",
      "-xFLAG-RAND",
      "http://example.invalid/tok",
      `https://user:pass@127.0.0.1:${port}/tok`,
      `http://127.0.0.1:${port}\\@example.invalid/tok`,
      "https://example.invalid:0/tok",
      "http://127.0.0.1:0/tok",
      "http://127.0.0.1/tok",
      `http://127.0.0.1:${port}/p\x1b]52;c;dGVzdA==\x07`,
      `http://127.0.0.1:${port}/p\r\nX-Injected: 1`,
      `http://example.invalid/${"a".repeat(2048)}`,
      "",
    ] as const;

    const hostileCodes = [
      "AB\x1b[31mCD",
      "CD\x07EF",
      "EF\r\nGH",
      "GH\x00IJ",
      "IJ\tKL",
      "KL\x7fMN",
      "MN\x1b]52;c;dGVzdA==\x07OP",
    ] as const;

    const fields = [
      "verification_uri",
      "verification_uri_complete",
      "user_code",
      "token_endpoint",
      "device_authorization_endpoint",
    ] as const;

    for (let i = 0; i < ITERATIONS; i += 1) {
      const field = pick(rng, fields);
      const value = field === "user_code" ? pick(rng, hostileCodes) : pick(rng, hostileUrls);
      const home = createIsolatedTestHome();
      try {
        servers.setMode({
          discovery: (issuerUrl, forbiddenUrl) => ({
            issuer: issuerUrl,
            device_authorization_endpoint: field === "device_authorization_endpoint" ? value : `${issuerUrl}/oauth/device`,
            token_endpoint: field === "token_endpoint" ? value : `${forbiddenUrl}/oauth/token`,
          }),
          device: (issuerUrl) => ({
            device_code: "dev-rand",
            user_code: field === "user_code" ? value : "ABCD-EFGH",
            verification_uri: field === "verification_uri" ? value : `${issuerUrl}/verify`,
            ...(field === "verification_uri_complete" ? { verification_uri_complete: value } : {}),
            expires_in: 60,
            interval: 1,
          }),
        });
        const result = await runFx(["login", "vercel"], {
          env: loginEnv(home, servers.issuerUrl),
          timeoutMs: 10_000,
        });
        const output = `${result.stdout}${result.stderr}`;
        const diag = `seed=${SEED} iter=${i} field=${field} value=${JSON.stringify(value.slice(0, 80))} code=${result.code} signal=${result.signal} timedOut=${result.timedOut} hits=${JSON.stringify(servers.hits())}`;
        expect(result.timedOut, diag).toBe(false);
        expect(result.signal, diag).toBeNull();
        expect(result.code, diag).not.toBe(0);
        expect(result.stderr, diag).not.toContain("panic:");
        expect(result.stderr, diag).not.toContain("reached unreachable");
        expect(output, diag).not.toContain("\x1b");
        expect(output, diag).not.toContain("\x07");
        if (value.length >= 4) {
          expect(output, diag).not.toContain(value.slice(0, 80));
        }
        expect(servers.hits().forbiddenHits, diag).toBe(0);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    }
  }, 60_000);
});

describe("fx_login cross-process logout revalidation", () => {
  function fxLoginEnv(home: string, gateway: ReturnType<typeof startSharedDynamicFakeGateway>, issuerUrl: string, trace?: string): Record<string, string | undefined> {
    return {
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_OAUTH_CLIENT_ID: "test-client",
      FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      AI_GATEWAY_API_KEY: "",
      VERCEL_OIDC_TOKEN: "",
      ...(trace ? { FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "auth,gateway" } : {}),
    };
  }

  function logoutCmd(home: string, issuerUrl: string, doneFile: string): string {
    return [
      "env",
      `HOME=${shellQuote(home)}`,
      "FX_DISABLE_KEYCHAIN=1",
      "FX_AUTO_UPGRADE=0",
      "FX_SOUND=0",
      "FX_OAUTH_CLIENT_ID=test-client",
      `FX_TEST_OAUTH_ISSUER_URL=${shellQuote(issuerUrl)}`,
      shellQuote(FX_BIN),
      "logout",
      "&&",
      "touch",
      shellQuote(doneFile),
    ].join(" ");
  }

  test("fx ask stops mid-turn after cross-process fx logout", async () => {
    const home = createIsolatedTestHome("fx-ask-logout-mid-");
    const trace = join(home, "trace.log");
    const done = join(home, "logged-out");
    const issuer = startSharedFakeIssuer({ refresh: () => "unexpected-refresh" });
    let calls = 0;
    const gateway = startSharedDynamicFakeGateway(() => {
      calls += 1;
      if (calls === 1) return fakeShellRun("c_lo", logoutCmd(home, issuer.issuerUrl, done));
      return fakeGatewayFinalText("MUST_NOT_SEND");
    });
    try {
      writeSharedFxLogin(home, issuer.issuerUrl, "tok-ask-old", { fxAccount: "acct_a" });
      const res = await runFx(["ask", "--yolo", "--no-save", "run logout"], {
        cwd: home,
        env: fxLoginEnv(home, gateway, issuer.issuerUrl, trace),
        timeoutMs: 20_000,
      });
      const diag = `trace=${trace} code=${res.code} calls=${calls} tokens=${JSON.stringify(gateway.requests.map((r) => bearer(r.headers)))} stderr=${res.stderr}`;
      expect(existsSync(done), diag).toBe(true);
      expect(anyFxLoginStored(home), diag).toBe(false);
      expect(calls, diag).toBe(1);
      expect(gateway.requests.map((r) => bearer(r.headers)), diag).toEqual(["tok-ask-old"]);
      expect(res.code, diag).not.toBe(0);
      expect(res.stdout, diag).not.toContain("MUST_NOT_SEND");
    } finally {
      gateway.stop();
      issuer.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 30_000);

  test("fx ask stops mid-turn when an older fx writes another account v1 login", async () => {
    const home = createIsolatedTestHome("fx-ask-old-v1-mid-");
    const trace = join(home, "trace.log");
    const done = join(home, "v1-swapped");
    const staged = join(home, "older-b-auth.json");
    const issuer = startSharedFakeIssuer({
      refresh: () => "unexpected-refresh",
      userinfo: (tok) => (tok === "tok-ask-a1" ? "acct_a" : tok === "tok-ask-b1" ? "acct_b" : null),
    });
    writeFileSync(staged, JSON.stringify({
      version: 1,
      issuer: issuer.issuerUrl,
      client_id: "test-client",
      access_token: "tok-ask-b1",
      refresh_token: "tok-ask-b1-r",
      expires_at_ms: Date.now() + 3_600_000,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: "team_other",
    }) + "\n", { mode: 0o600 });
    const swapCmd = `${logoutCmd(home, issuer.issuerUrl, `${done}.1`)} && mv -f ${shellQuote(staged)} ${shellQuote(join(home, ".fx", "auth.json"))} && touch ${shellQuote(done)}`;
    let calls = 0;
    const gateway = startSharedDynamicFakeGateway(() => {
      calls += 1;
      if (calls === 1) return fakeShellRun("c_ask_v1", swapCmd);
      return fakeGatewayFinalText("MUST_NOT_SEND_ASK_V1");
    });
    try {
      writeSharedFxLogin(home, issuer.issuerUrl, "tok-ask-a1", { fxAccount: "acct_a" });
      const res = await runFx(["ask", "--yolo", "--no-save", "swap v1 login"], {
        cwd: home,
        env: fxLoginEnv(home, gateway, issuer.issuerUrl, trace),
        timeoutMs: 20_000,
      });
      const diag = `trace=${trace} code=${res.code} calls=${calls} tokens=${JSON.stringify(gateway.requests.map((r) => bearer(r.headers)))} stderr=${res.stderr}`;
      expect(existsSync(done), diag).toBe(true);
      expect(calls, diag).toBe(1);
      expect(gateway.requests.map((r) => bearer(r.headers)), diag).toEqual(["tok-ask-a1"]);
      expect(res.code, diag).not.toBe(0);
      expect(res.stderr, diag).toContain("old fx login changed");
      expect(readFileSync(trace, "utf8"), diag).toContain("outcome=refused_old_login");
      expect(res.stdout, diag).not.toContain("MUST_NOT_SEND_ASK_V1");
    } finally {
      gateway.stop();
      issuer.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 30_000);

  test("fx ask subagent stops after cross-process fx logout", async () => {
    const home = createIsolatedTestHome("fx-subagent-logout-");
    const trace = join(home, "trace.log");
    const done = join(home, "child-logged-out");
    const issuer = startSharedFakeIssuer({ refresh: () => "unexpected-refresh" });
    let childCalls = 0;
    let mainCalls = 0;
    const gateway = startSharedDynamicFakeGateway((body) => {
      const msgs = (JSON.parse(body).prompt ?? []) as Array<{ role?: string; content?: unknown }>;
      const isChild = !msgs.some((m) => m.role === "user" && JSON.stringify(m.content).includes("spawn helper"));
      if (isChild) {
        childCalls += 1;
        if (childCalls === 1) return fakeShellRun("c_child_lo", logoutCmd(home, issuer.issuerUrl, done));
        return fakeGatewayFinalText("CHILD_MUST_NOT_SEND");
      }
      mainCalls += 1;
      if (mainCalls === 1) {
        return fakeGatewayToolCall("c_spawn", "subagent", {
          request: { action: "message", agent: "helper", message: "CHILD_LOGOUT_TASK" },
        });
      }
      if (mainCalls === 2) {
        return fakeGatewayToolCall("c_wait", "subagent", { request: { action: "wait" } });
      }
      return fakeGatewayFinalText("MAIN_MUST_NOT_SEND");
    });
    try {
      writeSharedFxLogin(home, issuer.issuerUrl, "tok-sub-old", { fxAccount: "acct_a" });
      const res = await runFx(["ask", "--yolo", "spawn helper"], {
        cwd: home,
        env: fxLoginEnv(home, gateway, issuer.issuerUrl, trace),
        timeoutMs: 25_000,
      });
      const diag = `trace=${trace} code=${res.code} childCalls=${childCalls} mainCalls=${mainCalls} stderr=${res.stderr}`;
      expect(existsSync(done), diag).toBe(true);
      expect(anyFxLoginStored(home), diag).toBe(false);
      expect(childCalls, diag).toBe(1);
      expect(mainCalls, diag).toBeLessThanOrEqual(2);
      expect(res.stdout, diag).not.toContain("CHILD_MUST_NOT_SEND");
      expect(res.stdout, diag).not.toContain("MAIN_MUST_NOT_SEND");
    } finally {
      gateway.stop();
      issuer.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 30_000);

  test("fx ask fixed-seed fuzz across cross-process fx_login logout and switch", async () => {
    const SEED = 0x2026_f10a;
    const rng = seededRandom(SEED);
    const ops = ["logout", "logout_swap_b", "rotate_a", "keep"] as const;
    const steps: string[] = [];
    for (let i = 0; i < 8; i += 1) {
      const op = ops[Math.floor(rng() * ops.length)]!;
      steps.push(`${i}:${op}`);
      const home = createIsolatedTestHome(`fx-ask-fuzz-${i}-`);
      const trace = join(home, "trace.log");
      const done = join(home, "done");
      const issuer = startSharedFakeIssuer({ refresh: () => "unexpected-refresh" });
      const oldTok = `tok-fz-a-${i}`;
      const newTok = `tok-fz-a2-${i}`;
      const bTok = `tok-fz-b-${i}`;
      let calls = 0;
      const gateway = startSharedDynamicFakeGateway(() => {
        calls += 1;
        if (calls === 1) {
          let cmd = `touch ${shellQuote(done)}`;
          if (op === "logout") {
            cmd = logoutCmd(home, issuer.issuerUrl, done);
          } else if (op === "logout_swap_b") {
            // Stage a separate v2 keyed login for account B, then sign out A and move B in.
            const stageHome = createIsolatedTestHome(`fx-ask-fuzz-stage-${i}-`);
            signInKeyedFxLogin(stageHome, {
              version: 2,
              issuer: issuer.issuerUrl,
              client_id: "test-client",
              access_token: bTok,
              refresh_token: "b-refresh",
              expires_at_ms: Date.now() + 3_600_000,
              scope: "openid offline_access use:ai-gateway",
              token_type: "Bearer",
              team_id: "team_fixture",
              team_slug: "example-team",
              account_id: "acct_b",
            });
            cmd = [
              logoutCmd(home, issuer.issuerUrl, `${done}.1`),
              "&&",
              `cp -R ${shellQuote(join(stageHome, ".fx", "logins"))} ${shellQuote(join(home, ".fx", "logins"))}`,
              "&&",
              `cp -R ${shellQuote(join(stageHome, ".fx", "credentials"))} ${shellQuote(join(home, ".fx", "credentials"))}`,
              "&&",
              `cp ${shellQuote(join(stageHome, ".fx", "logins.json"))} ${shellQuote(join(home, ".fx", "logins.json"))}`,
              "&&",
              `rm -rf ${shellQuote(stageHome)}`,
              "&&",
              `touch ${shellQuote(done)}`,
            ].join(" ");
          } else if (op === "rotate_a") {
            const staged = join(home, "staged-auth.json");
            writeFileSync(staged, JSON.stringify({
              version: 1,
              issuer: issuer.issuerUrl,
              client_id: "test-client",
              access_token: newTok,
              refresh_token: "rotate-refresh",
              expires_at_ms: Date.now() + 3_600_000,
              scope: "openid offline_access use:ai-gateway",
              token_type: "Bearer",
              team_id: "team_fixture",
              team_slug: "example-team",
              fx_account: "acct_a",
            }) + "\n", { mode: 0o600 });
            cmd = `mv -f ${shellQuote(staged)} ${shellQuote(join(home, ".fx", "auth.json"))} && touch ${shellQuote(done)}`;
          }
          return fakeShellRun(`c_${i}`, cmd);
        }
        return fakeGatewayFinalText(`STEP2_${i}`);
      });
      try {
        writeSharedFxLogin(home, issuer.issuerUrl, oldTok, { fxAccount: "acct_a" });
        const res = await runFx(["ask", "--yolo", "--no-save", `turn ${i}`], {
          cwd: home,
          env: fxLoginEnv(home, gateway, issuer.issuerUrl, trace),
          timeoutMs: 20_000,
        });
        const sent = gateway.requests.map((r) => bearer(r.headers));
        const diag = `seed=0x${SEED.toString(16)} steps=${steps.join(",")} trace=${trace} code=${res.code} sent=${JSON.stringify(sent)} stderr=${res.stderr}`;
        expect(existsSync(done), diag).toBe(true);
        expect(sent[0], diag).toBe(oldTok);
        if (op === "logout" || op === "logout_swap_b") {
          expect(calls, diag).toBe(1);
          expect(sent.includes(bTok), diag).toBe(false);
          expect(res.code, diag).not.toBe(0);
        } else if (op === "rotate_a") {
          expect(calls, diag).toBe(2);
          expect(sent[1], diag).toBe(newTok);
          expect(res.code, diag).toBe(0);
        } else {
          expect(calls, diag).toBe(2);
          expect(sent[1], diag).toBe(oldTok);
          expect(res.code, diag).toBe(0);
        }
      } finally {
        gateway.stop();
        issuer.stop();
        cleanupIsolatedTestHome(home);
      }
    }
  }, 90_000);
});

describe("terminal OAuth refresh error classification", () => {
  type RefreshProvider = "fx" | Subscription;
  type TokenReply = { status: number; contentType: string; body: string };

  function startTokenServer() {
    let reply: TokenReply = {
      status: 500,
      contentType: "application/json",
      body: '{"error":"server_error"}',
    };
    let tokenCount = 0;
    let modelCount = 0;
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const base = `http://127.0.0.1:${server.port}`;
        const path = new URL(request.url).pathname;
        if (path === "/.well-known/openid-configuration") {
          return Response.json({
            issuer: base,
            device_authorization_endpoint: `${base}/oauth/device`,
            token_endpoint: `${base}/oauth/token`,
          });
        }
        if (path === "/oauth/token" || path === "/token") {
          tokenCount += 1;
          return new Response(reply.body, {
            status: reply.status,
            headers: { "content-type": reply.contentType },
          });
        }
        if (path === "/models") {
          return Response.json({
            models: [{
              slug: "gpt-5.4-mini",
              visibility: "list",
              supported_in_api: true,
              supported_reasoning_levels: [{ effort: "low" }],
              additional_speed_tiers: [],
              input_modalities: ["text"],
              context_window: 128000,
            }],
            data: [{
              id: "grok-4.20",
              model: "grok-4.20",
              api_backend: "responses",
              context_window: 1_000_000,
              supports_reasoning_effort: false,
              reasoning_efforts: [],
            }],
          });
        }
        if (path === "/modalities") {
          return Response.json({ models: [{ id: "grok-4.20", input_modalities: ["text"], output_modalities: ["text"] }] });
        }
        if (path === "/userinfo") {
          return Response.json({ sub: SUBSCRIPTION_ACCOUNT });
        }
        modelCount += 1;
        return new Response("unexpected model request", { status: 500 });
      },
    });
    afterTest.push(() => server.stop(true));
    return {
      baseUrl: `http://127.0.0.1:${server.port}`,
      setReply(next: TokenReply) {
        reply = next;
        tokenCount = 0;
        modelCount = 0;
      },
      tokenHits: () => tokenCount,
      modelHits: () => modelCount,
      stop: () => server.stop(true),
    };
  }

  function providerEnv(
    provider: RefreshProvider,
    home: string,
    baseUrl: string,
    gateway: ReturnType<typeof startSharedFakeGateway>,
    tracePath: string,
  ): Record<string, string | undefined> {
    const common: Record<string, string | undefined> = {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TRACE_LOG: tracePath,
    };
    if (provider === "fx") {
      return { ...common, FX_TEST_OAUTH_ISSUER_URL: baseUrl };
    }
    if (provider === "codex") {
      return {
        ...common,
        FX_PROVIDER: "codex",
        FX_MODEL: "gpt-5.4-mini",
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${baseUrl}/responses`,
        FX_TEST_OPENAI_CODEX_MODELS_URL: `${baseUrl}/models`,
        FX_TEST_CHATGPT_TOKEN_URL: `${baseUrl}/token`,
      };
    }
    return {
      ...common,
      FX_PROVIDER: "grok",
      FX_MODEL: "grok-4.20",
      FX_TEST_XAI_GROK_RESPONSES_URL: `${baseUrl}/responses`,
      FX_TEST_XAI_GROK_MODELS_URL: `${baseUrl}/models`,
      FX_TEST_XAI_GROK_MODALITIES_URL: `${baseUrl}/modalities`,
      FX_TEST_GROK_TOKEN_URL: `${baseUrl}/token`,
      FX_TEST_GROK_USERINFO_URL: `${baseUrl}/userinfo`,
    };
  }

  async function runRefreshCase(
    server: ReturnType<typeof startTokenServer>,
    gateway: ReturnType<typeof startSharedFakeGateway>,
    provider: RefreshProvider,
    reply: TokenReply,
    keeps: boolean,
    label: string,
  ): Promise<void> {
    const home = createIsolatedTestHome();
    try {
      let seeded: string;
      let subPath = "";
      if (provider === "fx") {
        writeKeyedFxLogin(home, server.baseUrl);
        seeded = JSON.stringify(fxLoginStoreSnapshot(home));
      } else {
        writeExpiredSubscriptionLogin(home, provider, subscriptionAccessToken(provider, "stale"));
        subPath = subscriptionAuthPath(home, provider);
        seeded = readFileSync(subPath, "utf8");
      }
      const tracePath = join(home, "trace.log");
      writeFileSync(tracePath, "");
      server.setReply(reply);

      const result = await runFx(["ask", "--json", "--no-save", "hello"], {
        env: providerEnv(provider, home, server.baseUrl, gateway, tracePath),
        timeoutMs: 15_000,
      });
      const diag = `${label} provider=${provider} status=${reply.status} body=${JSON.stringify(reply.body)} code=${result.code} signal=${result.signal} timedOut=${result.timedOut}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`;
      expect(result.timedOut, diag).toBe(false);
      expect(result.signal, diag).toBeNull();
      expect(result.code, diag).toBe(1);
      expect(server.tokenHits(), diag).toBe(1);
      expect(server.modelHits(), diag).toBe(0);
      expect(gateway.requests, diag).toHaveLength(0);

      const trace = readFileSync(tracePath, "utf8");
      if (keeps) {
        if (provider === "fx") {
          expect(JSON.stringify(fxLoginStoreSnapshot(home)), diag).toBe(seeded);
        } else {
          expect(readFileSync(subPath, "utf8"), diag).toBe(seeded);
        }
        expect(trace, diag).not.toContain("saved_login=clear");
        expect(JSON.parse(result.stdout).error, diag).toBe("CredentialTemporarilyUnavailable");
      } else {
        if (provider === "fx") {
          expect(anyFxLoginStored(home), diag).toBe(false);
        } else {
          expect(existsSync(subPath), diag).toBe(false);
        }
        expect(trace, diag).toContain("saved_login=clear");
      }
    } finally {
      cleanupIsolatedTestHome(home);
    }
  }

  test("keeps saved logins on non-terminal statuses and bodies and retires only on terminal JSON errors", async () => {
    const server = startTokenServer();
    const gateway = startFakeGateway([]);
    const json = "application/json";
    const html = "text/html";
    const cases: Array<{ provider: RefreshProvider; reply: TokenReply; keeps: boolean }> = [
      { provider: "fx", reply: { status: 401, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "fx", reply: { status: 403, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "fx", reply: { status: 404, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "fx", reply: { status: 403, contentType: html, body: '<html>blocked "invalid_grant"</html>' }, keeps: true },
      { provider: "fx", reply: { status: 400, contentType: json, body: '{"error":"temporarily_unavailable","error_description":"invalid_grant"}' }, keeps: true },
      { provider: "fx", reply: { status: 400, contentType: json, body: '{"error":"access_denied"}' }, keeps: true },
      { provider: "fx", reply: { status: 400, contentType: json, body: '{"error":{"code":"invalid_grant"}}' }, keeps: true },
      { provider: "fx", reply: { status: 400, contentType: json, body: '{"error":"invalid_grant","error_description":"token revoked"}' }, keeps: false },
      { provider: "codex", reply: { status: 403, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "codex", reply: { status: 404, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "codex", reply: { status: 403, contentType: html, body: '<html>blocked "invalid_grant"</html>' }, keeps: true },
      { provider: "codex", reply: { status: 401, contentType: html, body: '<html>blocked "invalid_grant"</html>' }, keeps: true },
      { provider: "codex", reply: { status: 400, contentType: json, body: '{"error":"temporarily_unavailable","error_description":"invalid_grant"}' }, keeps: true },
      { provider: "codex", reply: { status: 400, contentType: json, body: '{"error":{"message":"invalid_grant"}}' }, keeps: true },
      { provider: "codex", reply: { status: 400, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: false },
      { provider: "codex", reply: { status: 401, contentType: json, body: '{"error":{"code":"refresh_token_reused"}}' }, keeps: false },
      { provider: "grok", reply: { status: 401, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "grok", reply: { status: 403, contentType: html, body: '<html>blocked "invalid_grant"</html>' }, keeps: true },
      { provider: "grok", reply: { status: 404, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: true },
      { provider: "grok", reply: { status: 400, contentType: json, body: '{"error":"temporarily_unavailable","error_description":"invalid_grant"}' }, keeps: true },
      { provider: "grok", reply: { status: 400, contentType: json, body: '{"error":"invalid_grant"}' }, keeps: false },
    ];
    for (let i = 0; i < cases.length; i += 1) {
      const c = cases[i]!;
      await runRefreshCase(server, gateway, c.provider, c.reply, c.keeps, `case=${i}`);
    }
  }, 60_000);

  test("fixed-seed randomized refresh error replies match terminal deletion rules", async () => {
    const SEED = 20261225;
    const ITERATIONS = 18;
    const rng = mulberry32(SEED);
    const server = startTokenServer();
    const gateway = startFakeGateway([]);
    const providers: readonly RefreshProvider[] = ["fx", "codex", "grok"];
    const statuses = [400, 401, 403, 404, 429, 502] as const;
    const payloads = [
      { kind: "top_invalid_grant", contentType: "application/json", body: '{"error":"invalid_grant"}' },
      { kind: "nested_reused", contentType: "application/json", body: '{"error":{"code":"refresh_token_reused"}}' },
      { kind: "desc_only", contentType: "application/json", body: '{"error":"temporarily_unavailable","error_description":"invalid_grant"}' },
      { kind: "html_quoted", contentType: "text/html", body: '<html>"invalid_grant"</html>' },
      { kind: "access_denied", contentType: "application/json", body: '{"error":"access_denied"}' },
      { kind: "non_json", contentType: "text/plain", body: "invalid_grant" },
    ] as const;

    for (let i = 0; i < ITERATIONS; i += 1) {
      const provider = pick(rng, providers);
      const status = pick(rng, statuses);
      const payload = pick(rng, payloads);
      const terminal = provider === "codex"
        ? (status === 400 || status === 401) && (payload.kind === "top_invalid_grant" || payload.kind === "nested_reused")
        : status === 400 && payload.kind === "top_invalid_grant";
      await runRefreshCase(
        server,
        gateway,
        provider,
        { status, contentType: payload.contentType, body: payload.body },
        !terminal,
        `seed=${SEED} iter=${i} kind=${payload.kind}`,
      );
    }
  }, 60_000);
});

describe("provider error masking for rotated keys", () => {
  type RotationMode = "bearer_file" | "key_file" | "fx_login";
  type CliMode = "json" | "plain";
  type EnvelopeMode = "json" | "json_detail" | "plain";
  type AskResult = Awaited<ReturnType<typeof runFx>>;

  const KEY_FILE = "gateway-token.key";
  const PRIOR_KEY = "opaque_prior_key_01";
  const CURRENT_KEY = "opaque_curr_key_02";
  const PRIOR_MASK = "*".repeat(PRIOR_KEY.length);
  const CURRENT_MASK = "*".repeat(CURRENT_KEY.length);
  const BENIGN_DOTTED = "app.v1.release";
  // debug_trace matches comma-separated scope names literally (no wildcard).
  const TRACE_SCOPES = "gateway,auth,session";

  function isolatedPrivateHome(): { home: string; fxHome: string; tracePath: string } {
    const home = createIsolatedTestHome();
    chmodSync(home, 0o700);
    const fxHome = join(home, ".fx");
    mkdirSync(fxHome, { recursive: true, mode: 0o700 });
    chmodSync(fxHome, 0o700);
    afterTest.push(() => cleanupIsolatedTestHome(home));
    return { home, fxHome, tracePath: join(home, "trace.log") };
  }

  function writePrivateFile(path: string, content: string): void {
    const staged = `${path}.tmp`;
    writeFileSync(staged, content, { mode: 0o600 });
    chmodSync(staged, 0o600);
    renameSync(staged, path);
    chmodSync(path, 0o600);
  }

  function walkRegularFiles(dir: string): string[] {
    if (!existsSync(dir)) return [];
    const found: string[] = [];
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const full = join(dir, entry.name);
      if (entry.isDirectory()) found.push(...walkRegularFiles(full));
      else if (entry.isFile()) found.push(full);
    }
    return found.sort();
  }

  function buildAskEnv(
    home: string,
    fxHome: string,
    tracePath: string,
    extra: Record<string, string | undefined> = {},
  ): Record<string, string | undefined> {
    return {
      HOME: home,
      FX_HOME: fxHome,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      VERCEL_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: undefined,
      FX_GATEWAY_CHAT_URL: undefined,
      FX_TEST_OAUTH_ISSUER_URL: undefined,
      FX_MODEL: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_HERDR: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_SOUND: "0",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: TRACE_SCOPES,
      HTTP_PROXY: undefined,
      HTTPS_PROXY: undefined,
      ALL_PROXY: undefined,
      http_proxy: undefined,
      https_proxy: undefined,
      all_proxy: undefined,
      ...extra,
    };
  }

  function configureAuth(
    mode: RotationMode,
    home: string,
    fxHome: string,
    gatewayBaseUrl: string,
    issuerUrl: string,
    initialKey: string,
  ): { keyPath: string; envExtra: Record<string, string | undefined> } {
    const keyPath = join(fxHome, KEY_FILE);
    if (mode === "fx_login") {
      writeSharedFxLogin(home, issuerUrl, initialKey);
      return {
        keyPath,
        envExtra: {
          FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
          FX_GATEWAY_BASE_URL: gatewayBaseUrl,
          FX_GATEWAY_CHAT_URL: `${gatewayBaseUrl}/v4/ai/language-model`,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        },
      };
    }
    writePrivateFile(keyPath, `${initialKey}\n`);
    const gatewayEndpoint = mode === "key_file"
      ? { base_url: gatewayBaseUrl, key_file: KEY_FILE }
      : { base_url: gatewayBaseUrl, auth: { type: "bearer", file: KEY_FILE } };
    writePrivateFile(
      join(fxHome, "settings.json"),
      JSON.stringify({ gateway_endpoint: gatewayEndpoint, models: { gateway: FAKE_GATEWAY_MODEL } }) + "\n",
    );
    return { keyPath, envExtra: {} };
  }

  function errorResponse(envelope: EnvelopeMode, status: 400 | 403, message: string, detail = ""): Response {
    if (envelope === "plain") {
      return new Response(message, { status, headers: { "content-type": "text/plain" } });
    }
    if (envelope === "json_detail") {
      return Response.json({ error: { message, detail } }, { status });
    }
    return Response.json({ error: { message } }, { status });
  }

  function expectAllSinksClean(
    label: string,
    cliMode: CliMode,
    result: AskResult,
    fxHome: string,
    tracePath: string,
    canaries: readonly string[],
  ): { shownText: string; logText: string; traceText: string } {
    const baseDiag = `${label}: code=${result.code} signal=${result.signal} timedOut=${result.timedOut} trace=${tracePath}\nstdout=${JSON.stringify(result.stdout.slice(0, 600))}\nstderr=${JSON.stringify(result.stderr.slice(0, 600))}`;
    expect(result.timedOut, baseDiag).toBe(false);
    expect(result.signal, baseDiag).toBeNull();
    expect(result.code, baseDiag).not.toBe(0);
    expect(result.stderr, baseDiag).not.toContain("panic:");
    expect(result.stderr, baseDiag).not.toContain("reached unreachable");

    let shownText = result.stderr;
    if (cliMode === "json") {
      expect(result.stdout.trim().length, baseDiag).toBeGreaterThan(0);
      const parsed = JSON.parse(result.stdout) as { output?: unknown };
      shownText = typeof parsed.output === "string" ? parsed.output : "";
    }

    for (const canary of canaries) {
      expect(result.stdout, `${baseDiag}\nleaked in stdout`).not.toContain(canary);
      expect(result.stderr, `${baseDiag}\nleaked in stderr`).not.toContain(canary);
    }

    const sessionsDir = join(fxHome, "sessions", "v2");
    const savedFiles = walkRegularFiles(sessionsDir);
    const logFiles = savedFiles.filter((file) => basename(file) === "log.jsonl");
    expect(savedFiles.length, `${baseDiag}\nno saved session files under ${sessionsDir}`).toBeGreaterThan(0);
    expect(logFiles.length, `${baseDiag}\nno log.jsonl under ${sessionsDir}`).toBeGreaterThan(0);

    const logChunks: string[] = [];
    for (const file of savedFiles) {
      const content = readFileSync(file, "utf8");
      if (basename(file) === "log.jsonl") logChunks.push(content);
      for (const canary of canaries) {
        expect(content, `${baseDiag}\nleaked in saved file ${file}`).not.toContain(canary);
      }
    }
    const logText = logChunks.join("\n");
    expect(logText.length, `${baseDiag}\nempty saved log.jsonl`).toBeGreaterThan(0);

    expect(existsSync(tracePath), `${baseDiag}\ntrace log missing`).toBe(true);
    const traceText = readFileSync(tracePath, "utf8");
    expect(traceText.length, `${baseDiag}\ntrace log empty`).toBeGreaterThan(0);
    for (const canary of canaries) {
      expect(traceText, `${baseDiag}\nleaked in trace log`).not.toContain(canary);
    }

    return { shownText, logText, traceText };
  }

  function startMaskingHarness() {
    let onChat: (sentToken: string) => Response = () => new Response("unexpected", { status: 500 });
    let nextIssuedToken = CURRENT_KEY;
    const issuer = startFakeIssuer({ refresh: () => nextIssuedToken });
    const gateway = startDynamicFakeGateway(
      () => onChat(bearer(gateway.requests.at(-1)!.headers)),
      {
        usage: (url) => (url.pathname === "/coding-agent/v1/credits" ? Response.json({ balance: "5.00", token_pass: null }) : null),
      },
    );
    return {
      gateway,
      issuer,
      setChat(handler: (sentToken: string) => Response) {
        onChat = handler;
      },
      setIssuedToken(token: string) {
        nextIssuedToken = token;
      },
    };
  }

  function tokenTag(token: string, priorKey: string, currentKey: string): string {
    if (token === priorKey) return "prior";
    if (token === currentKey) return "curr";
    return "other";
  }

  for (const mode of ["bearer_file", "key_file", "fx_login"] as const) {
    test(`${mode} 401 rotation masks prior and current opaque keys across output, saved session, and trace`, async () => {
      const harness = startMaskingHarness();
      const expectedMasked = `rejected old=${PRIOR_MASK} new=${CURRENT_MASK}`;
      const rows: ReadonlyArray<{ cliMode: CliMode; status: 400 | 403; envelope: EnvelopeMode }> = [
        { cliMode: "json", status: 400, envelope: "json" },
        { cliMode: "plain", status: 400, envelope: "json" },
        { cliMode: "json", status: 403, envelope: "plain" },
        { cliMode: "plain", status: 403, envelope: "plain" },
      ];

      for (const row of rows) {
        const { home, fxHome, tracePath } = isolatedPrivateHome();
        try {
          const { keyPath, envExtra } = configureAuth(mode, home, fxHome, harness.gateway.baseUrl, harness.issuer.issuerUrl, PRIOR_KEY);
          harness.setIssuedToken(CURRENT_KEY);
          const refreshesBefore = harness.issuer.refreshes.length;
          const sentTags: string[] = [];
          harness.setChat((sent) => {
            sentTags.push(tokenTag(sent, PRIOR_KEY, CURRENT_KEY));
            if (sentTags.length === 1) {
              if (mode === "bearer_file" || mode === "key_file") {
                writePrivateFile(keyPath, `${CURRENT_KEY}\n`);
              }
              return unauthorized();
            }
            return errorResponse(row.envelope, row.status, `rejected old=${PRIOR_KEY} new=${CURRENT_KEY}`);
          });

          const args = row.cliMode === "json" ? ["ask", "--json", "hello"] : ["ask", "hello"];
          const result = await runFx(args, {
            cwd: home,
            env: buildAskEnv(home, fxHome, tracePath, envExtra),
            timeoutMs: TIMEOUT,
          });
          const label = `${mode} ${row.status} ${row.envelope}/${row.cliMode}`;
          expect(sentTags, label).toEqual(["prior", "curr"]);
          if (mode === "fx_login") {
            expect(harness.issuer.refreshes.length - refreshesBefore, label).toBe(1);
          }

          const { shownText, logText } = expectAllSinksClean(label, row.cliMode, result, fxHome, tracePath, [PRIOR_KEY, CURRENT_KEY]);
          expect(shownText, `${label}\nshown text did not contain exact masked keys`).toContain(expectedMasked);
          expect(result.stderr, `${label}\nstderr did not contain exact masked keys`).toContain(expectedMasked);
          expect(logText, `${label}\nsaved log.jsonl did not contain exact masked keys`).toContain(expectedMasked);
        } finally {
          cleanupIsolatedTestHome(home);
        }
      }
    }, TIMEOUT);
  }

  test("randomized rotated keys in provider errors stay masked across all sinks (seed 20261228)", async () => {
    const SEED = 20261228;
    const ITERATIONS = 20;
    const rng = mulberry32(SEED);
    const harness = startMaskingHarness();
    const modes = ["bearer_file", "key_file", "fx_login"] as const;
    const cliModes = ["json", "plain"] as const;
    const envelopes = ["json", "json_detail", "plain"] as const;
    const statuses = [400, 403] as const;
    const separators = [" ", "; ", " | "] as const;
    const benignWords = [BENIGN_DOTTED, "svc.node.ready", "edge.build.ok"] as const;

    for (let i = 0; i < ITERATIONS; i += 1) {
      const mode = pick(rng, modes);
      const cliMode = pick(rng, cliModes);
      const envelope = pick(rng, envelopes);
      const status = pick(rng, statuses);
      const tag = String(i).padStart(2, "0");
      const overlap = rng() < 0.25;
      const shared = `shared${tag}`;
      const priorKey = overlap ? `opaq_l${tag}_${shared}` : `opaque_prior_${tag}_canary`;
      const currentKey = overlap ? `${shared}_opaq_r${tag}` : `opaque_curr_${tag}_canary`;
      const includeCurrent = rng() < 0.85;
      const mergeOverlap = overlap && includeCurrent && rng() < 0.5;
      const benign = pick(rng, benignWords);

      const parts: string[] = [benign];
      const canaries: string[] = [currentKey, priorKey];
      if (mergeOverlap) {
        parts.push(`pair=opaq_l${tag}_${shared}_opaq_r${tag}`);
        canaries.push(`opaq_l${tag}_`, `_opaq_r${tag}`);
      } else {
        parts.push(`old=${priorKey}`);
        if (includeCurrent) {
          parts.push(`new=${currentKey}`);
        }
      }
      for (let j = parts.length - 1; j > 0; j -= 1) {
        const swap = Math.floor(rng() * (j + 1));
        [parts[j], parts[swap]] = [parts[swap]!, parts[j]!];
      }
      const message = `refused ${parts.join(pick(rng, separators))}`;
      const detail = `ctx ${priorKey}`;

      const { home, fxHome, tracePath } = isolatedPrivateHome();
      try {
        const { keyPath, envExtra } = configureAuth(mode, home, fxHome, harness.gateway.baseUrl, harness.issuer.issuerUrl, priorKey);
        harness.setIssuedToken(currentKey);
        const sentTags: string[] = [];
        harness.setChat((sent) => {
          sentTags.push(tokenTag(sent, priorKey, currentKey));
          if (sentTags.length === 1) {
            if (mode === "bearer_file" || mode === "key_file") {
              writePrivateFile(keyPath, `${currentKey}\n`);
            }
            return unauthorized();
          }
          return errorResponse(envelope, status, message, detail);
        });

        const args = cliMode === "json" ? ["ask", "--json", "hello"] : ["ask", "hello"];
        const result = await runFx(args, {
          cwd: home,
          env: buildAskEnv(home, fxHome, tracePath, envExtra),
          timeoutMs: TIMEOUT,
        });
        const label = `seed=${SEED} iter=${i} mode=${mode} status=${status} env=${envelope} cli=${cliMode} overlap=${overlap}`;
        expect(sentTags, label).toEqual(["prior", "curr"]);
        expectAllSinksClean(label, cliMode, result, fxHome, tracePath, canaries);
      } finally {
        cleanupIsolatedTestHome(home);
      }
    }
  }, 60_000);
});

describe("concurrent sign-out and sign-in preserve key mutation pins", () => {
  const KEY = "team_fixture";
  const envOf = (home: string, issuer: string, gw: ReturnType<typeof startSharedDynamicFakeGateway>, trace: string): Record<string, string | undefined> => ({
    HOME: home, AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_AUTO_UPGRADE: "0", FX_NO_OPEN_BROWSER: "1", FX_SOUND: "0",
    FX_OAUTH_CLIENT_ID: "test-client", FX_TEST_OAUTH_ISSUER_URL: issuer,
    FX_GATEWAY_BASE_URL: gw.baseUrl, FX_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`, FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_TEST_RECOVERY_RETRY_BUDGET_MS: "100", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "auth,gateway",
  });
  const seed = (home: string, issuer: string, access: string, refresh: string, expiresAtMs: number) =>
    signInKeyedFxLogin(home, {
      issuer, client_id: "test-client", access_token: access, refresh_token: refresh,
      expires_at_ms: expiresAtMs, scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer", team_id: KEY, team_slug: "example-team",
    });
  const entryPath = (home: string) => join(home, ".fx", "logins", `${KEY}.json`);
  const readJson = (path: string): Record<string, unknown> | null => (existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : null);
  const entryCred = (home: string): string | null => (readJson(entryPath(home))?.credential as string | undefined) ?? null;
  const seedLegacy = (home: string, issuer: string, withEntry: boolean) => {
    writeSharedFxLogin(home, issuer, "tok-leg-1", { refreshToken: "rt-leg-1", expiresAtMs: Date.now() - 60_000, fxAccount: null });
    if (!withEntry) return;
    mkdirSync(join(home, ".fx", "logins"), { recursive: true, mode: 0o700 });
    mkdirSync(join(home, ".fx", "credentials"), { recursive: true, mode: 0o700 });
    writeFileSync(entryPath(home), JSON.stringify({ version: 2, team_id: KEY, team_slug: "example-team", credential: OLD_RECORD_CREDENTIAL }) + "\n", { mode: 0o600 });
    writeFileSync(join(home, ".fx", "logins.json"), JSON.stringify({ version: 2, last: KEY, keys: [KEY] }) + "\n", { mode: 0o600 });
  };
  const diagOf = (label: string, trace: string, res: Awaited<ReturnType<typeof runFx>>, gw: ReturnType<typeof startSharedDynamicFakeGateway>, home: string) =>
    `${label} trace=${trace} code=${res.code} signal=${res.signal} timedOut=${res.timedOut} bearers=${JSON.stringify(allGatewayBearers(gw, []))} store=${JSON.stringify(fxLoginStoreSnapshot(home))} stderr=${res.stderr}`;
  const expectRejected = (res: Awaited<ReturnType<typeof runFx>>, gw: ReturnType<typeof startSharedDynamicFakeGateway>, retired: string[], diag: string) => {
    expect(res.timedOut, diag).toBe(false);
    expect(res.signal, diag).toBeNull();
    expect(res.code, diag).not.toBe(0);
    expect(gw.requests, diag).toHaveLength(0);
    const bearers = allGatewayBearers(gw, []);
    for (const tok of retired) expect(bearers, diag).not.toContain(tok);
  };

  async function runPaused(
    prefix: string,
    seedInitial: (home: string, issuer: string) => void,
    rotated: [string, string],
    mid: (ctx: { home: string; issuer: string; env: Record<string, string | undefined> }) => Promise<void>,
    reply?: () => Response | undefined,
  ) {
    const home = tempHome(prefix);
    const trace = join(home, "trace.log");
    const started = heldUntil();
    const gate = heldUntil();
    let hit = false;
    const oauth = startFakeOAuth([rotated[0]], "", async () => { hit = true; started.release(); await gate.hold; }, [rotated[1]], reply);
    const gw = startDynamicFakeGateway(() => fakeGatewayFinalText("OK"));
    const env = envOf(home, oauth.issuerUrl, gw, trace);
    seedInitial(home, oauth.issuerUrl);
    const ask = runFx(["ask", "--json", "--no-save", "hello"], { cwd: home, env, timeoutMs: TIMEOUT });
    try {
      await Promise.race([started.hold, ask.then((r) => { if (!hit) throw new Error(`exited before refresh code=${r.code} stderr=${r.stderr}`); })]);
      await mid({ home, issuer: oauth.issuerUrl, env });
      gate.release();
      return { home, trace, oauth, gw, res: await ask };
    } finally { gate.release(); }
  }

  test("paused refresh does not overwrite a newer credential or send the retired token", async () => {
    let c1Cred = "";
    let c1Path = "";
    let c2Cred = "";
    const run = await runPaused(
      "fx-keymut-swing-",
      (home, issuer) => { seed(home, issuer, "tok-c1", "rt-c1", Date.now() - 60_000); c1Cred = entryCred(home)!; c1Path = fxLoginCredentialPath(home, KEY)!; },
      ["tok-c1-rot", "rt-c1-rot"],
      async ({ home, issuer }) => { seed(home, issuer, "tok-c2", "rt-c2", Date.now() + 3_600_000); c2Cred = entryCred(home)!; expect(c2Cred).not.toBe(c1Cred); },
    );
    const diag = diagOf("swing", run.trace, run.res, run.gw, run.home);
    expectRejected(run.res, run.gw, ["tok-c1", "tok-c1-rot"], diag);
    expect(entryCred(run.home), diag).toBe(c2Cred);
    expect(storedKeyedFxLogin(run.home, KEY)?.access_token, diag).toBe("tok-c2");
    expect(readJson(c1Path)?.access_token, diag).toBe("tok-c1");
    expect(readJson(c1Path)?.refresh_token, diag).toBe("rt-c1");
  }, TIMEOUT);

  test("paused refresh after swing and fx logout does not resurrect the entry or rewrite c1", async () => {
    let c1Path = "";
    const run = await runPaused(
      "fx-keymut-logout-",
      (home, issuer) => { seed(home, issuer, "tok-c1", "rt-c1", Date.now() - 60_000); c1Path = fxLoginCredentialPath(home, KEY)!; },
      ["tok-c1-rot", "rt-c1-rot"],
      async ({ home, issuer, env }) => {
        seed(home, issuer, "tok-c2", "rt-c2", Date.now() + 3_600_000);
        const out = await runFx(["logout"], { cwd: home, env, timeoutMs: TIMEOUT });
        expect(out.code, out.stderr).toBe(0);
        expect(anyFxLoginStored(home)).toBe(false);
      },
    );
    const diag = diagOf("swing-logout", run.trace, run.res, run.gw, run.home);
    expectRejected(run.res, run.gw, ["tok-c1", "tok-c1-rot"], diag);
    expect(existsSync(entryPath(run.home)), diag).toBe(false);
    expect(anyFxLoginStored(run.home), diag).toBe(false);
    expect(readJson(c1Path)?.access_token, diag).toBe("tok-c1");
    expect(readJson(c1Path)?.refresh_token, diag).toBe("rt-c1");
  }, TIMEOUT);

  test("legacy 0.0.21 auth.json refreshes cleanly with and without a keyed entry", async () => {
    for (const withEntry of [false, true]) {
      const home = tempHome(`fx-keymut-leg-${withEntry ? "e" : "p"}-`);
      const trace = join(home, "trace.log");
      const oauth = startFakeOAuth(["tok-leg-2"], "", undefined, ["rt-leg-2"]);
      const gw = startDynamicFakeGateway(() => fakeGatewayFinalText("LEGACY_OK"));
      const env = envOf(home, oauth.issuerUrl, gw, trace);
      seedLegacy(home, oauth.issuerUrl, withEntry);
      const r1 = await runFx(["ask", "--json", "--no-save", "first"], { cwd: home, env, timeoutMs: TIMEOUT });
      const d1 = diagOf(`legacy1:${withEntry}`, trace, r1, gw, home);
      expect(r1.code, d1).toBe(0);
      expect(oldFxRecord(home)?.access_token, d1).toBe("tok-leg-2");
      expect(oldFxRecord(home)?.refresh_token, d1).toBe("rt-leg-2");
      expect(withEntry ? entryCred(home) : existsSync(join(home, ".fx", "logins.json")), d1).toBe(withEntry ? OLD_RECORD_CREDENTIAL : false);
      const r2 = await runFx(["ask", "--json", "--no-save", "second"], { cwd: home, env, timeoutMs: TIMEOUT });
      const d2 = diagOf(`legacy2:${withEntry}`, trace, r2, gw, home);
      expect(r2.code, d2).toBe(0);
      expect(gw.requests.map((r) => bearer(r.headers)), d2).toEqual(["tok-leg-2", "tok-leg-2"]);
      expect(oauth.requests.filter((r) => r.path === "/oauth/token"), d2).toHaveLength(1);
    }
  }, TIMEOUT);

  test("legacy 0.0.21 keyed entry keeps a newer credential after a swing during paused refresh", async () => {
    let c2Cred = "";
    const run = await runPaused(
      "fx-keymut-leg-swing-",
      (home, issuer) => seedLegacy(home, issuer, true),
      ["tok-leg-rot", "rt-leg-rot"],
      async ({ home, issuer }) => { seed(home, issuer, "tok-c2", "rt-c2", Date.now() + 3_600_000); c2Cred = entryCred(home)!; },
    );
    const diag = diagOf("legacy-swing", run.trace, run.res, run.gw, run.home);
    expectRejected(run.res, run.gw, ["tok-leg-1", "tok-leg-rot"], diag);
    expect(entryCred(run.home), diag).toBe(c2Cred);
    expect(storedKeyedFxLogin(run.home, KEY)?.access_token, diag).toBe("tok-c2");
    expect(oldFxRecord(run.home)?.access_token, diag).toBe("tok-leg-rot");
    expect(oldFxRecord(run.home)?.refresh_token, diag).toBe("rt-leg-rot");
  }, TIMEOUT);

  test("fixed-seed fuzz preserves key pins across logout, invalid_grant, and credential swings", async () => {
    const SEED = 20261201;
    const rng = mulberry32(SEED);
    const modes = ["swing", "swing_logout", "swing_logout_swing", "logout_direct", "none"] as const;
    for (let i = 0; i < 24; i += 1) {
      const mode = pick(rng, modes);
      const reply = pick(rng, ["ok", "invalid_grant"] as const);
      const [tok1, rt1, tok1Rot, rt1Rot] = [`tok-1-${i}`, `rt-1-${i}`, `tok-1r-${i}`, `rt-1r-${i}`];
      let [c1Cred, c1Path] = ["", ""];
      let expected: { tok: string; cred: string; path: string } | null = null;
      let pendingLogout: ReturnType<typeof runFx> | null = null;
      const run = await runPaused(
        `fx-keymut-fz-${i}-`,
        (home, issuer) => { seed(home, issuer, tok1, rt1, Date.now() - 60_000); c1Cred = entryCred(home)!; c1Path = fxLoginCredentialPath(home, KEY)!; },
        [tok1Rot, rt1Rot],
        async ({ home, issuer, env }) => {
          if (mode === "logout_direct") {
            pendingLogout = runFx(["logout"], { cwd: home, env: { ...env, FX_TEST_AUTH_LOCK_CONTENTION: "1" }, timeoutMs: TIMEOUT });
            await waitForFileText(join(home, ".fx", "auth-lock-contention"), "contended");
          } else if (mode.startsWith("swing")) {
            seed(home, issuer, `tok-2-${i}`, `rt-2-${i}`, Date.now() + 3_600_000);
            let tok: string | null = `tok-2-${i}`;
            if (mode !== "swing") { expect((await runFx(["logout"], { cwd: home, env, timeoutMs: TIMEOUT })).code).toBe(0); tok = null; }
            if (mode === "swing_logout_swing") { seed(home, issuer, `tok-3-${i}`, `rt-3-${i}`, Date.now() + 3_600_000); tok = `tok-3-${i}`; }
            if (tok) expected = { tok, cred: entryCred(home)!, path: fxLoginCredentialPath(home, KEY)! };
          }
        },
        () => (reply === "invalid_grant" ? Response.json({ error: "invalid_grant" }, { status: 400 }) : undefined),
      );
      try {
        const outRes = pendingLogout ? await pendingLogout : null;
        const diag = diagOf(`seed=${SEED} iter=${i} mode=${mode} reply=${reply}`, run.trace, run.res, run.gw, run.home);
        expect(run.res.timedOut, diag).toBe(false);
        expect(run.res.signal, diag).toBeNull();
        if (outRes) expect(outRes.code, `${diag} logout=${outRes.stderr}`).toBe(0);
        if (mode === "logout_direct" || mode === "swing_logout" || (mode === "none" && reply === "invalid_grant")) {
          expect(existsSync(entryPath(run.home)), diag).toBe(false);
          expect(anyFxLoginStored(run.home), diag).toBe(false);
        }
        if (mode === "swing_logout") {
          expect(readJson(c1Path)?.refresh_token, diag).not.toBe(rt1Rot);
          if (reply === "ok") expect(readJson(c1Path)?.refresh_token, diag).toBe(rt1);
        }
        if (expected) {
          expect(readJson(expected.path)?.access_token, diag).toBe(expected.tok);
          expect(entryCred(run.home), diag).not.toBe(c1Cred);
          expect(readJson(c1Path)?.refresh_token, diag).not.toBe(rt1Rot);
          if (reply === "ok") {
            expect(entryCred(run.home), diag).toBe(expected.cred);
            expect(storedKeyedFxLogin(run.home, KEY)?.access_token, diag).toBe(expected.tok);
          }
        }
        if (mode === "none" && reply === "ok") {
          expect(run.res.code, diag).toBe(0);
          expect(storedKeyedFxLogin(run.home, KEY)?.access_token, diag).toBe(tok1Rot);
        } else if (mode !== "logout_direct" || reply === "invalid_grant") {
          expectRejected(run.res, run.gw, [tok1, tok1Rot], diag);
        }
      } finally { run.oauth.stop(); run.gw.stop(); rmSync(run.home, { recursive: true, force: true }); }
    }
  }, 120_000);
});
