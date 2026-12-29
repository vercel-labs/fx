import { expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { deflateSync } from "node:zlib";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runTeardownSync } from "../evals/eval-helpers";
import { completion as configuredCompletion, createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { pngChunk } from "./fixtures/image-encoding";
import { waitForCondition, withoutEscapes } from "./fixtures/shared-helpers";
import { createHeldSseStream, sseData } from "./fixtures/tool-stream-parity";
import { bearer, unauthorized } from "./fx-login-fakes";
import { anyFxLoginStored } from "./fx-login-store";
import {
  fakeGatewayPermissionDecision,
  fakeGatewaySse,
  fakeGatewayTitleDefault,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  TITLE_GENERATION_MARKER,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  type FakeGatewayModel,
} from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
const IS_TSAN = existsSync(FX_BIN) && readFileSync(FX_BIN).includes("__tsan_init");
const TIMEOUT = 30_000;
const WARM_TTL_MS = 2_500;
const MID_TURN_TTL_MS = 4_000;
const WARM_MODEL = "anthropic/claude-opus-5.5";
const ALT_MODEL = "openai/gpt-6.3-astra";
const CONTROL_KEY = "fake-warming-control-key";
const SUBJECT_KEY = "fake-warming-subject-key";
const TEAM_ALPHA = { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" };
const TEAM_BETA = { id: "team_beta", slug: "beta-team", name: "Beta Team" };
const CLIENT_ID = "test-client";

const CATALOG: FakeGatewayModel[] = [
  {
    id: WARM_MODEL,
    type: "language",
    owned_by: "anthropic",
    tags: ["explicit-caching", "reasoning", "tool-use"],
    context_window: 1_000_000,
    max_tokens: 64_000,
    reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "max"] }],
    fast_options: [{ type: "toggle" }],
    pricing: { input: "0.003", output: "0.015", fast: { input: "0.006", output: "0.03" } },
  },
  {
    id: ALT_MODEL,
    type: "language",
    owned_by: "openai",
    tags: ["tool-use"],
    context_window: 1_000_000,
    max_tokens: 64_000,
    pricing: { input: "0.003", output: "0.015" },
  },
];

type RecordedRequest = {
  index: number;
  at: number;
  isPing: boolean;
  isControl: boolean;
  sessionId: string;
  traceKind: string;
  parentTrace: string;
  model: string;
  token: string;
  team: string;
  reasoning: unknown;
  speed: unknown;
  status: number;
  body: string;
};

async function waitUntil(check: () => boolean, description: string, timeoutMs = TIMEOUT): Promise<void> {
  const ok = await waitForCondition(check, timeoutMs);
  if (!ok) throw new Error(`timed out waiting for ${description}`);
}

function warmingReply(ping: boolean, text?: string): Response {
  return fakeGatewaySse([
    ...(ping || !text ? [] : [{ type: "text-delta", id: "answer_1", delta: text }]),
    {
      type: "finish",
      finishReason: ping ? { unified: "length", raw: "max_tokens" } : { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 9_000, noCache: 0, cacheRead: ping ? 4_242 : 1_000, cacheWrite: ping ? 0 : 8_000 },
        outputTokens: { total: 1 },
      },
    },
  ]);
}

function makeWorkspaceHome(settings: Record<string, unknown> = {}) {
  const home = realpathSync(createIsolatedTestHome());
  const workspace = join(home, "workspace");
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(fxDir, "settings.json"), `${JSON.stringify({ session_titles: false, ...settings })}\n`, { mode: 0o600 });
  return { home, workspace, fxDir };
}

function seedFxLogin(home: string, issuerUrl: string, accessToken: string, refreshToken: string) {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const authPath = join(fxDir, "auth.json");
  writeFileSync(
    authPath,
    `${JSON.stringify({
      version: 1,
      issuer: issuerUrl,
      client_id: CLIENT_ID,
      access_token: accessToken,
      refresh_token: refreshToken,
      expires_at_ms: Date.now() + 60 * 60 * 1000,
      scope: "openid offline_access use:ai-gateway",
      token_type: "Bearer",
      team_id: TEAM_ALPHA.id,
      team_slug: TEAM_ALPHA.slug,
    })}\n`,
    { mode: 0o600 },
  );
  chmodSync(authPath, 0o600);
  return authPath;
}

function startTeamIssuer() {
  const revoked = new Set<string>();
  const revocations: string[] = [];
  const pending = new Set<() => void>();
  const handle = async (request: Request): Promise<Response> => {
    const url = new URL(request.url);
    const issuer = `http://127.0.0.1:${server.port}`;
    if (request.method === "GET" && url.pathname === "/.well-known/openid-configuration") {
      return Response.json({
        issuer,
        device_authorization_endpoint: `${issuer}/oauth/device`,
        token_endpoint: `${issuer}/oauth/token`,
        revocation_endpoint: `${issuer}/oauth/revoke`,
      });
    }
    if (request.method === "GET" && url.pathname === "/v2/teams") {
      return Response.json({ teams: [TEAM_ALPHA, TEAM_BETA] });
    }
    if (request.method === "POST" && url.pathname === "/oauth/revoke") {
      const form = new URLSearchParams(await request.text());
      const token = form.get("token") ?? "";
      revocations.push(token);
      if (token) revoked.add(token);
      return Response.json({ revoked: true });
    }
    return new Response("not found", { status: 404 });
  };
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch: (request) => untilStopped(pending, handle(request), "issuer stopped"),
  });
  return {
    url: `http://127.0.0.1:${server.port}`,
    revoked,
    revocations,
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
}

function startWarmingGateway(options: {
  revokedTokens?: Set<string>;
  onSubjectTurn?: (rec: RecordedRequest) => Response | Promise<Response>;
  onSubjectPing?: (rec: RecordedRequest) => Response | Promise<Response>;
} = {}) {
  const records: RecordedRequest[] = [];
  const host = startDynamicFakeGateway(async (body) => {
    const headers = host.requests.at(-1)!.headers;
    const parsed = JSON.parse(body) as {
      maxOutputTokens?: number;
      reasoning?: unknown;
      providerOptions?: { gateway?: { speed?: unknown } };
    };
    const token = bearer(headers);
    const isControl = token === CONTROL_KEY;
    const isPing = parsed.maxOutputTokens === 1;
    const rec: RecordedRequest = {
      index: records.length,
      at: Date.now(),
      isPing,
      isControl,
      sessionId: headers.get("x-session-id") ?? "",
      traceKind: headers.get("x-ai-trace-kind") ?? "",
      parentTrace: headers.get("x-ai-parent-trace-id") ?? "",
      model: headers.get("ai-language-model-id") ?? "",
      token,
      team: headers.get("x-vercel-ai-gateway-team") ?? "",
      reasoning: parsed.reasoning,
      speed: parsed.providerOptions?.gateway?.speed,
      status: 200,
      body,
    };
    records.push(rec);

    if (isControl) {
      if (isPing) return warmingReply(true);
      const match = body.match(/CTRL_TICK_(\d+)/g);
      const tag = match?.at(-1)?.replace("CTRL_TICK_", "CTRL_DONE_") ?? "CTRL_DONE";
      return warmingReply(false, tag);
    }

    if (options.revokedTokens?.has(token)) {
      rec.status = 401;
      return unauthorized();
    }

    if (isPing) return options.onSubjectPing ? options.onSubjectPing(rec) : warmingReply(true);
    if (options.onSubjectTurn) return options.onSubjectTurn(rec);
    return warmingReply(false, "SUBJECT_REPLY_DONE");
  }, {
    models: CATALOG,
    classifierDecision: "clear",
    usage: (url) => (
      url.pathname === "/coding-agent/v1/credits"
        ? Response.json({ balance: "100.00", total_used: "0.00" })
        : null
    ),
  });

  const controlPings = () => records.filter((r) => r.isControl && r.isPing);
  const subjectPings = () => records.filter((r) => !r.isControl && r.isPing);
  const subjectPingsAfter = (count: number) => subjectPings().slice(count);

  return { host, records, controlPings, subjectPings, subjectPingsAfter };
}

function baseEnv(home: string, gw: ReturnType<typeof startWarmingGateway>, extra: Record<string, string | undefined> = {}) {
  return {
    HOME: home,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_NO_OPEN_BROWSER: "1",
    FX_PERMISSION_MODE: "full-access",
    FX_GATEWAY_BASE_URL: gw.host.baseUrl,
    FX_GATEWAY_CHAT_URL: gw.host.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gw.host.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gw.host.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gw.host.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_GEMINI_BASE_URL: gw.host.baseUrl,
    FX_TEST_CACHE_WARMING_TTL_MS: String(WARM_TTL_MS),
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    ...extra,
  };
}

async function launchTui(
  home: string,
  workspace: string,
  gw: ReturnType<typeof startWarmingGateway>,
  extraEnv: Record<string, string | undefined>,
) {
  const session = await TmuxSession.create({
    cwd: workspace,
    width: 140,
    height: 40,
    isolated: true,
    remainOnExit: true,
    env: baseEnv(home, gw, extraEnv),
  });
  await session.waitForComposer(TIMEOUT);
  return session;
}

// A fresh control turn resets the control session's 6-ping warming cap, then
// waits for `count` real pings carrying that turn's marker instead of a sleep,
// so leftover pings from an earlier tick cannot consume slots.
async function startControlClock(gw: ReturnType<typeof startWarmingGateway>, ttlMs = WARM_TTL_MS) {
  const { home, workspace } = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
  let session: TmuxSession | null = null;
  let tick = 0;
  try {
    session = await launchTui(home, workspace, gw, {
      AI_GATEWAY_API_KEY: CONTROL_KEY,
      FX_MODEL: WARM_MODEL,
      FX_TEST_CACHE_WARMING_TTL_MS: String(ttlMs),
    });
    return {
      session,
      async waitForPings(count = 2) {
        tick += 1;
        const marker = `CTRL_TICK_${tick}`;
        await session!.sendText(marker);
        await session!.waitForReplyAndTurnEnd(`CTRL_DONE_${tick}`, TIMEOUT);
        await waitUntil(
          () => gw.controlPings().filter((r) => r.body.includes(marker)).length >= count,
          `${count} control pings for ${marker}`,
          ttlMs * (count + 5),
        );
      },
      async close() {
        await session?.kill();
        session = null;
        cleanupIsolatedTestHome(home);
      },
    };
  } catch (err) {
    await session?.kill();
    cleanupIsolatedTestHome(home);
    throw err;
  }
}

function assertCapHeadroom(pings: RecordedRequest[], kinds?: string[]) {
  if (!kinds) {
    expect(pings.length, "pings before change").toBeGreaterThanOrEqual(1);
    expect(pings.length, "pings before change (leaves >= 3 of 6-ping cap)").toBeLessThanOrEqual(3);
    return;
  }
  for (const kind of kinds) {
    const count = pings.filter((r) => r.traceKind === kind).length;
    expect(count, `${kind} pings before change`).toBeGreaterThanOrEqual(1);
    expect(count, `${kind} pings before change (leaves >= 3 of 6-ping cap)`).toBeLessThanOrEqual(3);
  }
}

function delegatingTurnHandler() {
  return (rec: RecordedRequest): Response => {
    if (rec.traceKind === "subagent" || rec.body.includes("You are the subagent")) {
      return warmingReply(false, "CHILD_WARM_DONE");
    }
    if (rec.body.includes('"warm_delegate_call"')) {
      return warmingReply(false, "MAIN_DELEGATED_DONE");
    }
    return fakeGatewayToolCall("warm_delegate_call", "subagent", {
      request: { action: "message", agent: "worker", message: "Reply CHILD_WARM_DONE." },
    });
  };
}

tmuxTest("unchanged idle Claude session keeps warming while cache_warming false never pings", async () => {
  const gw = startWarmingGateway();
  const off = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL }, cache_warming: false });
  let offSession: TmuxSession | null = null;
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    offSession = await launchTui(off.home, off.workspace, gw, { AI_GATEWAY_API_KEY: SUBJECT_KEY, FX_MODEL: WARM_MODEL });
    control = await startControlClock(gw);
    await offSession.sendText("warm disabled check");
    await offSession.waitForReplyAndTurnEnd("SUBJECT_REPLY_DONE", TIMEOUT);
    await control.waitForPings(2);
    expect(gw.controlPings().length).toBeGreaterThanOrEqual(2);
    expect(gw.subjectPings()).toHaveLength(0);
  } finally {
    await offSession?.kill();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["cleanup off", () => cleanupIsolatedTestHome(off.home)],
    ]);
  }
}, 60_000);

tmuxTest("logout stops cache warming for main and subagent and rejects old token", async () => {
  const issuer = startTeamIssuer();
  const gw = startWarmingGateway({
    revokedTokens: issuer.revoked,
    onSubjectTurn: delegatingTurnHandler(),
  });
  const subj = makeWorkspaceHome({
    provider: "gateway",
    credential_source: "fx_login",
    models: { gateway: WARM_MODEL },
  });
  const authPath = seedFxLogin(subj.home, issuer.url, "tok-logout-access", "tok-logout-refresh");
  let session: TmuxSession | null = null;
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      FX_TEST_OAUTH_ISSUER_URL: issuer.url,
      FX_OAUTH_CLIENT_ID: CLIENT_ID,
    });
    control = await startControlClock(gw);

    await session.sendText("delegate warm");
    await session.waitForReplyAndTurnEnd("MAIN_DELEGATED_DONE", TIMEOUT);
    await waitUntil(
      () => gw.subjectPings().some((r) => r.traceKind === "main") && gw.subjectPings().some((r) => r.traceKind === "subagent"),
      "main and subagent initial pings",
      WARM_TTL_MS * 6,
    );

    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    await waitUntil(
      () => !existsSync(authPath) && !anyFxLoginStored(subj.home),
      "logout to remove saved login",
      TIMEOUT,
    );
    const pingsAtLogoutDone = gw.subjectPings().length;
    assertCapHeadroom(gw.subjectPings().slice(0, pingsAtLogoutDone), ["main", "subagent"]);
    await waitUntil(
      () => issuer.revocations.length >= 2,
      "logout to revoke tokens",
      TIMEOUT,
    );
    await control.waitForPings(2);

    const revokedPings = gw.subjectPings().filter((r) => r.status === 401);
    const postLogoutPings = gw.subjectPingsAfter(pingsAtLogoutDone);
    expect({
      revokedProbes: revokedPings.map((r) => ({ traceKind: r.traceKind, status: r.status, token: r.token })),
      postLogout: postLogoutPings.map((r) => ({ traceKind: r.traceKind, status: r.status, token: r.token, team: r.team })),
    }).toEqual({ revokedProbes: [], postLogout: [] });
  } finally {
    await session?.kill();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["issuer.stop", () => issuer.stop()],
      ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)],
    ]);
  }
}, 60_000);

tmuxTest("team switch via login stops warming with the old team header", async () => {
  const issuer = startTeamIssuer();
  const gw = startWarmingGateway({ onSubjectTurn: delegatingTurnHandler() });
  const subj = makeWorkspaceHome({
    provider: "gateway",
    credential_source: "fx_login",
    models: { gateway: WARM_MODEL },
  });
  seedFxLogin(subj.home, issuer.url, "tok-team-access", "tok-team-refresh");
  let session: TmuxSession | null = null;
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      FX_TEST_OAUTH_ISSUER_URL: issuer.url,
      FX_OAUTH_CLIENT_ID: CLIENT_ID,
    });
    control = await startControlClock(gw);

    await session.sendText("delegate warm");
    await session.waitForReplyAndTurnEnd("MAIN_DELEGATED_DONE", TIMEOUT);
    await waitUntil(
      () => gw.subjectPings().some((r) => r.traceKind === "main") && gw.subjectPings().some((r) => r.traceKind === "subagent"),
      "main and subagent initial pings",
      WARM_TTL_MS * 6,
    );
    expect(gw.subjectPings().every((r) => r.team === TEAM_ALPHA.id)).toBe(true);

    await session.sendText("/login");
    await session.waitForPane((pane) => pane.toLowerCase().includes("vercel"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.toLowerCase().includes("oauth") && pane.toLowerCase().includes("api-key"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes(TEAM_BETA.slug) || pane.includes(TEAM_BETA.name), TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForText(`Changed Vercel team to ${TEAM_BETA.name}`, TIMEOUT);

    const before = gw.subjectPings().length;
    assertCapHeadroom(gw.subjectPings().slice(0, before), ["main", "subagent"]);
    await control.waitForPings(2);
    const stale = gw.subjectPingsAfter(before).map((r) => ({ traceKind: r.traceKind, team: r.team }));
    expect(stale).toEqual([]);
  } finally {
    await session?.kill();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["issuer.stop", () => issuer.stop()],
      ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)],
    ]);
  }
}, 60_000);

tmuxTest("provider switch stops gateway cache warming", async () => {
  const local = createConfiguredProviderFixture(
    (body) => configuredCompletion(body.model, "LOCAL_REPLY"),
    { "/v1/models": () => Response.json({ data: [{ id: "local-model" }] }) },
  );
  const gw = startWarmingGateway({ onSubjectTurn: delegatingTurnHandler() });
  let session: TmuxSession | null = null;
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    writeFileSync(
      local.settingsPath,
      `${JSON.stringify({
        ...local.settings,
        provider: "gateway",
        session_titles: false,
        models: { ...local.settings.models, gateway: WARM_MODEL },
      })}\n`,
      { mode: 0o600 },
    );
    session = await launchTui(local.home, local.workspace, gw, { AI_GATEWAY_API_KEY: SUBJECT_KEY });
    control = await startControlClock(gw);

    await session.sendText("delegate warm");
    await session.waitForReplyAndTurnEnd("MAIN_DELEGATED_DONE", TIMEOUT);
    await waitUntil(
      () => gw.subjectPings().some((r) => r.traceKind === "main") && gw.subjectPings().some((r) => r.traceKind === "subagent"),
      "main and subagent initial pings",
      WARM_TTL_MS * 6,
    );

    await session.sendText("/provider local");
    await session.waitForText("Switched to local", TIMEOUT);
    const before = gw.subjectPings().length;
    assertCapHeadroom(gw.subjectPings().slice(0, before), ["main", "subagent"]);
    await control.waitForPings(2);
    expect(local.requests).toHaveLength(0);
    const stale = gw.subjectPingsAfter(before).map((r) => ({ traceKind: r.traceKind, model: r.model }));
    expect(stale).toEqual([]);
  } finally {
    await session?.kill();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["local.close", () => local.close()],
    ]);
  }
}, 60_000);

tmuxTest("model command and picker stop stale cache warming", async () => {
  const gw = startWarmingGateway();
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  const results: Record<string, string[]> = {};
  try {
    control = await startControlClock(gw);
    for (const mode of ["command", "picker"] as const) {
      const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
      let session: TmuxSession | null = null;
      try {
        session = await launchTui(subj.home, subj.workspace, gw, { AI_GATEWAY_API_KEY: SUBJECT_KEY });
        const pingsAtStart = gw.subjectPings().length;
        await session.sendText(`warm before model ${mode}`);
        await session.waitForReplyAndTurnEnd("SUBJECT_REPLY_DONE", TIMEOUT);
        await waitUntil(() => gw.subjectPings().length > pingsAtStart, `${mode} initial ping`, WARM_TTL_MS * 6);

        if (mode === "command") {
          await session.sendText(`/model ${ALT_MODEL}`);
        } else {
          await session.sendKeys("C-p");
          await session.waitForText(ALT_MODEL, TIMEOUT);
          await session.sendLiteral("astra");
          await session.waitForPane(
            (pane) => pane.includes(ALT_MODEL) && !pane.split("\n").some((line) => line.includes(WARM_MODEL) && !line.startsWith("┃")),
            TIMEOUT,
          );
          await session.sendKeys("Enter");
        }
        await session.waitForPane((pane) => pane.includes("Switched") && pane.includes(ALT_MODEL), TIMEOUT);

        const before = gw.subjectPings().length;
        assertCapHeadroom(gw.subjectPings().slice(pingsAtStart, before));
        await control.waitForPings(2);
        results[mode] = gw.subjectPingsAfter(before).map((r) => r.model);
      } finally {
        await session?.kill();
        cleanupIsolatedTestHome(subj.home);
      }
    }
    expect(results).toEqual({ command: [], picker: [] });
  } finally {
    await control?.close();
    gw.host.stop();
  }
}, 120_000);

tmuxTest("effort command, picker, Ctrl+T, and fast mode stop stale cache warming", async () => {
  const gw = startWarmingGateway();
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  const results: Record<string, Array<{ reasoning: unknown; speed: unknown }>> = {};
  try {
    control = await startControlClock(gw);
    const cases: Array<{
      name: string;
      settings: Record<string, unknown>;
      apply: (session: TmuxSession) => Promise<void>;
    }> = [
      {
        name: "effortCommand",
        settings: { provider: "gateway", models: { gateway: WARM_MODEL }, effort: "high" },
        apply: async (session) => {
          await session.sendText("/effort low");
          await session.waitForText(`Reasoning effort set to low for ${WARM_MODEL}`, TIMEOUT);
        },
      },
      {
        name: "effortPicker",
        settings: { provider: "gateway", models: { gateway: WARM_MODEL }, effort: "high" },
        apply: async (session) => {
          await session.sendText("/effort");
          await session.waitForText("Effort ", TIMEOUT);
          await session.sendLiteral("low");
          await session.waitForPane((pane) => pane.includes("Effort 1"), TIMEOUT);
          await session.sendKeys("Enter");
          await session.waitForText(`Reasoning effort set to low for ${WARM_MODEL}`, TIMEOUT);
        },
      },
      {
        name: "ctrlT",
        settings: { provider: "gateway", models: { gateway: WARM_MODEL }, effort: "high" },
        apply: async (session) => {
          await session.sendKeys("C-t");
          await session.waitForPane((pane) => pane.includes("· max"), TIMEOUT);
        },
      },
      {
        name: "fast",
        settings: { provider: "gateway", models: { gateway: WARM_MODEL } },
        apply: async (session) => {
          await session.sendText("/fast on");
          await session.waitForText("fast: on", TIMEOUT);
        },
      },
    ];

    for (const item of cases) {
      const subj = makeWorkspaceHome(item.settings);
      let session: TmuxSession | null = null;
      try {
        session = await launchTui(subj.home, subj.workspace, gw, { AI_GATEWAY_API_KEY: SUBJECT_KEY });
        const pingsAtStart = gw.subjectPings().length;
        await session.sendText(`warm before ${item.name}`);
        await session.waitForReplyAndTurnEnd("SUBJECT_REPLY_DONE", TIMEOUT);
        await waitUntil(() => gw.subjectPings().length > pingsAtStart, `${item.name} initial ping`, WARM_TTL_MS * 6);
        if (item.name !== "fast") {
          expect(gw.subjectPings().at(-1)!.reasoning).toBe("high");
        }

        await item.apply(session);
        const before = gw.subjectPings().length;
        assertCapHeadroom(gw.subjectPings().slice(pingsAtStart, before));
        await control.waitForPings(2);
        results[item.name] = gw.subjectPingsAfter(before).map((r) => ({ reasoning: r.reasoning, speed: r.speed }));
      } finally {
        await session?.kill();
        cleanupIsolatedTestHome(subj.home);
      }
    }
    expect(results).toEqual({ effortCommand: [], effortPicker: [], ctrlT: [], fast: [] });
  } finally {
    await control?.close();
    gw.host.stop();
  }
}, 180_000);

tmuxTest("mid-turn model, effort, fast, and logout changes do not re-arm a stale snapshot", async () => {
  const issuer = startTeamIssuer();
  let held = createHeldSseStream();
  let turnArrived = false;
  const gw = startWarmingGateway({
    revokedTokens: issuer.revoked,
    onSubjectTurn: () => {
      turnArrived = true;
      return held.response;
    },
  });
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  const results: Record<string, Array<{ model: string; reasoning: unknown; speed: unknown; status: number }>> = {};
  try {
    control = await startControlClock(gw, MID_TURN_TTL_MS);
    for (const kind of ["model", "effort", "fast", "logout"] as const) {
      held = createHeldSseStream();
      turnArrived = false;
      const isLogout = kind === "logout";
      const subj = makeWorkspaceHome({
        provider: "gateway",
        models: { gateway: WARM_MODEL },
        ...(isLogout ? { credential_source: "fx_login" } : { effort: "high" }),
      });
      const authPath = isLogout
        ? seedFxLogin(subj.home, issuer.url, "tok-midturn-access", "tok-midturn-refresh")
        : null;
      let session: TmuxSession | null = null;
      try {
        session = await launchTui(subj.home, subj.workspace, gw, {
          FX_TEST_CACHE_WARMING_TTL_MS: String(MID_TURN_TTL_MS),
          ...(isLogout
            ? { FX_TEST_OAUTH_ISSUER_URL: issuer.url, FX_OAUTH_CLIENT_ID: CLIENT_ID }
            : { AI_GATEWAY_API_KEY: SUBJECT_KEY }),
        });
        const pingsAtStart = gw.subjectPings().length;
        const sentAt = Date.now();
        await session.sendText(`held turn ${kind}`);
        await waitUntil(() => turnArrived, `${kind} held turn request`, TIMEOUT);

        if (kind === "model") {
          await session.sendText(`/model ${ALT_MODEL}`);
          await session.waitForText(`Next turn will use ${ALT_MODEL}`, TIMEOUT);
        } else if (kind === "effort") {
          await session.sendText("/effort low");
          await session.waitForText(`Next turn will use reasoning effort low for ${WARM_MODEL}`, TIMEOUT);
        } else if (kind === "fast") {
          await session.sendText("/fast on");
          await session.waitForText("fast: on", TIMEOUT);
        } else {
          await session.sendText("/logout");
          await session.waitForText("Signed out of fx.", TIMEOUT);
          await waitUntil(
            () => !existsSync(authPath!) && !anyFxLoginStored(subj.home),
            "mid-turn logout to remove saved login",
            TIMEOUT,
          );
        }

        // Guard against hitting the 0.9 * TTL ping interval (strictly below the
        // 0.95 * TTL late cutoff) before releasing the held turn, which would
        // suppress arming even on an unfixed binary.
        expect(Date.now() - sentAt, `${kind} elapsed ms before held turn release`).toBeLessThan(MID_TURN_TTL_MS * 0.9);
        const marker = `HELD_${kind.toUpperCase()}_DONE`;
        held.sendRaw(sseData({ type: "text-delta", id: "answer_1", delta: marker }));
        held.sendRaw(sseData({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: {
            inputTokens: { total: 9_000, noCache: 0, cacheRead: 1_000, cacheWrite: 8_000 },
            outputTokens: { total: 1 },
          },
        }));
        held.sendRaw("data: [DONE]\n\n");
        held.close();

        await session.waitForReplyAndTurnEnd(marker, TIMEOUT);
        await control.waitForPings(2);
        results[kind] = gw.subjectPingsAfter(pingsAtStart).map((r) => ({
          model: r.model,
          reasoning: r.reasoning,
          speed: r.speed,
          status: r.status,
        }));
      } finally {
        held.close();
        await session?.kill();
        cleanupIsolatedTestHome(subj.home);
      }
    }
    expect(results).toEqual({ model: [], effort: [], fast: [], logout: [] });
  } finally {
    held.close();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["issuer.stop", () => issuer.stop()],
    ]);
  }
}, 120_000);

function startAbortTrackingGateway(options: {
  revokedTokens: Set<string>;
  onHeldPingArrived: () => void;
  onHeldPingAbort: () => void;
}) {
  const records: RecordedRequest[] = [];
  const pending = new Set<() => void>();
  let heldCount = 0;
  let releaseHeld: (() => void) | null = null;
  const heldPromise = new Promise<Response>((resolve) => {
    releaseHeld = () => resolve(unauthorized());
  });
  const handle = async (request: Request): Promise<Response> => {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/coding-agent/v1/models") {
      return Response.json({ data: CATALOG });
    }
    if (request.method === "GET" && url.pathname === "/coding-agent/v1/credits") {
      return Response.json({ balance: "100.00", total_used: "0.00" });
    }
    if (request.method !== "POST") return new Response("not found", { status: 404 });
    const body = await request.text();
    if (body.includes('"permission_decision"')) return fakeGatewayPermissionDecision("clear");
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();

    const parsed = JSON.parse(body) as {
      maxOutputTokens?: number;
      reasoning?: unknown;
      providerOptions?: { gateway?: { speed?: unknown } };
    };
    const token = bearer(request.headers);
    const isControl = token === CONTROL_KEY;
    const isPing = parsed.maxOutputTokens === 1;
    const rec: RecordedRequest = {
      index: records.length,
      at: Date.now(),
      isPing,
      isControl,
      sessionId: request.headers.get("x-session-id") ?? "",
      traceKind: request.headers.get("x-ai-trace-kind") ?? "",
      parentTrace: request.headers.get("x-ai-parent-trace-id") ?? "",
      model: request.headers.get("ai-language-model-id") ?? "",
      token,
      team: request.headers.get("x-vercel-ai-gateway-team") ?? "",
      reasoning: parsed.reasoning,
      speed: parsed.providerOptions?.gateway?.speed,
      status: 200,
      body,
    };
    records.push(rec);

    if (isControl) {
      if (isPing) return warmingReply(true);
      const match = body.match(/CTRL_TICK_(\d+)/g);
      const tag = match?.at(-1)?.replace("CTRL_TICK_", "CTRL_DONE_") ?? "CTRL_DONE";
      return warmingReply(false, tag);
    }
    if (isPing && heldCount === 0) {
      heldCount += 1;
      request.signal.addEventListener("abort", () => {
        options.onHeldPingAbort();
        releaseHeld?.();
      }, { once: true });
      options.onHeldPingArrived();
      return heldPromise;
    }
    if (options.revokedTokens.has(token)) {
      rec.status = 401;
      return unauthorized();
    }
    if (isPing) return warmingReply(true);
    return warmingReply(false, "SUBJECT_REPLY_DONE");
  };
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch: (request) => untilStopped(pending, handle(request), "gateway stopped"),
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  const host = {
    baseUrl,
    chatUrl: `${baseUrl}/v4/ai/language-model`,
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
  const controlPings = () => records.filter((r) => r.isControl && r.isPing);
  const subjectPings = () => records.filter((r) => !r.isControl && r.isPing);
  const subjectPingsAfter = (count: number) => subjectPings().slice(count);
  return {
    host,
    records,
    controlPings,
    subjectPings,
    subjectPingsAfter,
    releaseHeldPing() {
      releaseHeld?.();
    },
  };
}

tmuxTest("logout cancels an in-flight cache-warming ping", async () => {
  const issuer = startTeamIssuer();
  let heldPingArrived = false;
  let heldPingAborted = false;
  const gw = startAbortTrackingGateway({
    revokedTokens: issuer.revoked,
    onHeldPingArrived: () => { heldPingArrived = true; },
    onHeldPingAbort: () => { heldPingAborted = true; },
  }) as unknown as ReturnType<typeof startWarmingGateway> & { releaseHeldPing: () => void };
  const subj = makeWorkspaceHome({
    provider: "gateway",
    credential_source: "fx_login",
    models: { gateway: WARM_MODEL },
  });
  const authPath = seedFxLogin(subj.home, issuer.url, "tok-inflight-access", "tok-inflight-refresh");
  let session: TmuxSession | null = null;
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      FX_TEST_OAUTH_ISSUER_URL: issuer.url,
      FX_OAUTH_CLIENT_ID: CLIENT_ID,
    });
    control = await startControlClock(gw);

    await session.sendText("warm held ping");
    await session.waitForReplyAndTurnEnd("SUBJECT_REPLY_DONE", TIMEOUT);
    await waitUntil(() => heldPingArrived, "in-flight initial ping to arrive", WARM_TTL_MS * 6);
    expect(heldPingAborted).toBe(false);

    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    await waitUntil(
      () => !existsSync(authPath) && !anyFxLoginStored(subj.home),
      "logout to remove saved login",
      TIMEOUT,
    );
    const pingsAtLogoutDone = gw.subjectPings().length;
    assertCapHeadroom(gw.subjectPings().slice(0, pingsAtLogoutDone));

    // Wait two fresh control pings so a prompt abort has ample time to arrive
    // and any follow-up ping would also be observed before releasing ping-1.
    await control.waitForPings(2);
    const abortedAfterLogout = heldPingAborted;
    const extraPings = gw.subjectPingsAfter(pingsAtLogoutDone).map((r) => ({ status: r.status, token: r.token, team: r.team }));
    expect({ abortedAfterLogout, extraPings }).toEqual({ abortedAfterLogout: true, extraPings: [] });
  } finally {
    gw.releaseHeldPing();
    await session?.kill();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["issuer.stop", () => issuer.stop()],
      ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)],
    ]);
  }
}, 60_000);

function anySessionLogContains(home: string, needle: string): boolean {
  const dir = join(home, ".fx", "sessions", "v2");
  if (!existsSync(dir)) return false;
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const logPath = join(dir, entry.name, "log.jsonl");
    if (existsSync(logPath) && readFileSync(logPath, "utf8").includes(needle)) return true;
  }
  return false;
}

tmuxTest("logout during a running subagent turn does not re-arm stale warming or crash", async () => {
  const issuer = startTeamIssuer();
  const encoder = new TextEncoder();
  let childController: ReadableStreamDefaultController<Uint8Array> | null = null;
  let childClosed = false;
  let childCancelled = false;
  const queuedChildChunks: string[] = [];
  const childResponse = new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        childController = controller;
        for (const chunk of queuedChildChunks.splice(0)) controller.enqueue(encoder.encode(chunk));
        if (childClosed) controller.close();
      },
      cancel() {
        childCancelled = true;
        childClosed = true;
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
  const closeChildStream = () => {
    if (childClosed) return;
    childClosed = true;
    try {
      childController?.close();
    } catch {
      // Stream already cancelled or closed.
    }
  };
  const sendChildChunk = (chunk: string) => {
    if (childClosed) return;
    if (childController) childController.enqueue(encoder.encode(chunk));
    else queuedChildChunks.push(chunk);
  };

  let childTurnArrived = false;
  const gw = startWarmingGateway({
    revokedTokens: issuer.revoked,
    onSubjectTurn: (rec) => {
      if (rec.traceKind === "subagent" || rec.body.includes("You are the subagent")) {
        if (!childTurnArrived) {
          childTurnArrived = true;
          return childResponse;
        }
        return warmingReply(false, "CHILD_EXTRA_DONE");
      }
      if (rec.body.includes('"warm_held_child_call"')) {
        return warmingReply(false, "MAIN_DELEGATED_DONE");
      }
      return fakeGatewayToolCall("warm_held_child_call", "subagent", {
        request: { action: "message", agent: "worker", message: "Finish your turn." },
      });
    },
  });
  const subj = makeWorkspaceHome({
    provider: "gateway",
    credential_source: "fx_login",
    models: { gateway: WARM_MODEL },
  });
  const authPath = seedFxLogin(subj.home, issuer.url, "tok-sub-midturn-access", "tok-sub-midturn-refresh");
  let session: TmuxSession | null = null;
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      FX_TEST_CACHE_WARMING_TTL_MS: String(MID_TURN_TTL_MS),
      FX_TEST_OAUTH_ISSUER_URL: issuer.url,
      FX_OAUTH_CLIENT_ID: CLIENT_ID,
    });
    control = await startControlClock(gw, MID_TURN_TTL_MS);

    const sentAt = Date.now();
    await session.sendText("delegate held warm");
    await session.waitForReplyAndTurnEnd("MAIN_DELEGATED_DONE", TIMEOUT);
    await waitUntil(() => childTurnArrived, "subagent held turn request", TIMEOUT);
    expect(childCancelled).toBe(false);

    await session.sendText("/logout");
    await session.waitForText("Signed out of fx.", TIMEOUT);
    await waitUntil(
      () => !existsSync(authPath) && !anyFxLoginStored(subj.home),
      "logout to remove saved login",
      TIMEOUT,
    );
    const pingsAtLogoutDone = gw.subjectPings().length;
    expect(pingsAtLogoutDone).toBe(0);
    expect(childCancelled, "subagent turn still running after /logout").toBe(false);
    expect(session.paneStatus(), "fx alive after /logout").toEqual({ dead: false, status: null });
    await waitUntil(() => issuer.revocations.length >= 2, "logout to revoke tokens", TIMEOUT);

    // Guard against hitting the 0.9 * TTL ping interval (strictly below the
    // 0.95 * TTL late cutoff) before releasing the held subagent turn, which
    // would suppress arming even on an unfixed binary.
    expect(Date.now() - sentAt, "elapsed ms before held subagent release").toBeLessThan(MID_TURN_TTL_MS * 0.9);
    expect(anySessionLogContains(subj.home, "HELD_CHILD_DONE"), "marker absent before releasing child stream").toBe(false);
    sendChildChunk(sseData({ type: "text-delta", id: "answer_1", delta: "HELD_CHILD_DONE" }));
    sendChildChunk(sseData({
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 9_000, noCache: 0, cacheRead: 1_000, cacheWrite: 8_000 },
        outputTokens: { total: 1 },
      },
    }));
    sendChildChunk("data: [DONE]\n\n");
    closeChildStream();

    await waitUntil(
      () => anySessionLogContains(subj.home, "HELD_CHILD_DONE"),
      "subagent reply persisted after logout",
      TIMEOUT,
    );
    await control.waitForPings(2);
    expect(session.paneStatus(), "fx alive after subagent finished and two control pings").toEqual({ dead: false, status: null });

    const revokedProbes = gw.subjectPings()
      .filter((r) => r.status === 401)
      .map((r) => ({ traceKind: r.traceKind, status: r.status, token: r.token, team: r.team }));
    const postLogout = gw.subjectPingsAfter(pingsAtLogoutDone)
      .map((r) => ({ traceKind: r.traceKind, status: r.status, token: r.token, team: r.team }));

    await session.sendText("/quit");
    await waitUntil(() => session!.paneStatus().dead, "fx exit after /quit", TIMEOUT);
    expect(session.paneStatus()).toEqual({ dead: true, status: 0 });

    expect({
      revokedProbes,
      postLogout,
    }).toEqual({
      revokedProbes: [],
      postLogout: [],
    });
  } finally {
    closeChildStream();
    await session?.kill();
    await control?.close();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["issuer.stop", () => issuer.stop()],
      ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)],
    ]);
  }
}, 60_000);

const MIB = 1024 * 1024, ABORT_MEMORY_BYTES = 3 * 1024 * MIB;
const CHAT_A_FINAL_LIMIT_MIB = 384, CHAT_A_PEAK_LIMIT_MIB = 512;
const CHAT_B_FINAL_LIMIT_MIB = 256, CHAT_B_PEAK_LIMIT_MIB = 320;
const FUZZ_PEAK_LIMIT_MIB = 300;
const MEMORY_CATALOG: FakeGatewayModel[] = [{ ...CATALOG[0]!, tags: ["explicit-caching", "reasoning", "tool-use", "vision", "file-input"] }];
const toMiB = (bytes: number) => Number((bytes / MIB).toFixed(1));
const shellTool = (id: string, command: string, yieldMs = 30_000) =>
  fakeGatewayToolCall(id, "shell", { request: { action: "run", command, profile: "clean", yield_time_ms: yieldMs } });
const make256KiBShell = (tag: string) => `LC_ALL=C awk 'BEGIN{for(k=0;k<4096;k++) printf "${tag}_%06d_${"a".repeat(51)}\\n", k}'`;
const finishHeld = (stream: ReturnType<typeof createHeldSseStream>, delta: string) => {
  stream.sendRaw(sseData({ type: "text-delta", id: "answer_1", delta }));
  stream.sendRaw(sseData({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 9_000, noCache: 0, cacheRead: 1_000, cacheWrite: 8_000 }, outputTokens: { total: 1 } } }));
  stream.sendRaw("data: [DONE]\n\n");
  stream.close();
};
const makeXorshift32 = (seed: number) => {
  let state = seed >>> 0 || 1;
  return () => { state ^= state << 13; state ^= state >>> 17; state ^= state << 5; return state >>> 0; };
};

// Writes `count` deterministic ~2.1 MiB valid 8-bit RGB PNGs (incompressible xorshift32 noise rows).
function writeDeterministicPngs(dir: string, prefix: string, count: number, seedBase: number): string[] {
  mkdirSync(dir, { recursive: true });
  const width = 1920, height = 1080, noiseRows = 380, stride = width * 3;
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0); ihdr.writeUInt32BE(height, 4); ihdr[8] = 8; ihdr[9] = 2;
  const head = Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), pngChunk("IHDR", ihdr)]);
  const end = pngChunk("IEND", Buffer.alloc(0));
  return Array.from({ length: count }, (_, idx) => {
    const raw = Buffer.alloc(height * (1 + stride));
    const next = makeXorshift32(Math.imul(seedBase + idx, 0x9e3779b1) + 0x85ebca6b);
    for (let y = 0; y < noiseRows; y++) for (let i = 0; i < stride; i += 4) raw.writeUInt32LE(next(), y * (1 + stride) + 1 + i);
    const path = join(dir, `${prefix}_${String(idx).padStart(2, "0")}.png`);
    writeFileSync(path, Buffer.concat([head, pngChunk("IDAT", deflateSync(raw, { level: 1 })), end]));
    return path;
  });
}

function createMemoryWatchdog(pid: number, abortBytes = ABORT_MEMORY_BYTES) {
  let peakRssBytes = 0, aborted = false, lastRssBytes: number | null = null;
  const poll = () => {
    if (aborted) return lastRssBytes;
    const ps = Bun.spawnSync(["ps", "-o", "rss=", "-p", String(pid)], { stdout: "pipe", stderr: "ignore", timeout: 5_000 });
    const kib = ps.exitCode === 0 ? Number.parseInt(ps.stdout.toString().trim(), 10) : Number.NaN;
    if (!Number.isSafeInteger(kib) || kib <= 0) return lastRssBytes;
    lastRssBytes = kib * 1024;
    peakRssBytes = Math.max(peakRssBytes, lastRssBytes);
    if (lastRssBytes > abortBytes) { aborted = true; try { process.kill(pid, "SIGKILL"); } catch { /* exited */ } }
    return lastRssBytes;
  };
  const timer = setInterval(poll, 150);
  poll();
  return { poll, aborted: () => aborted, summary: () => ({ aborted, finalRssMiB: toMiB(poll() ?? peakRssBytes), peakRssMiB: toMiB(peakRssBytes) }), stop: () => clearInterval(timer) };
}

async function consumeRequestMetadata(request: Request) {
  const reader = request.body?.getReader(), decoder = new TextDecoder("latin1");
  let totalBytes = 0, tail = "", isPing = false, isSubagent = (request.headers.get("x-ai-trace-kind") ?? "") === "subagent";
  while (reader) {
    const { done, value } = await reader.read();
    if (done) break;
    totalBytes += value.byteLength;
    const win = tail + decoder.decode(value);
    if (!isPing && /"maxOutputTokens"\s*:\s*1(?=[,\s}])/.test(win)) isPing = true;
    if (!isSubagent && win.includes("You are the subagent")) isSubagent = true;
    tail = win.length > 64 ? win.slice(-64) : win;
  }
  return { totalBytes, isPing, isSubagent };
}

const traceSummary = (tracePath: string) => {
  const text = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
  return { armed: (text.match(/event=armed\b/g) ?? []).length, pings: (text.match(/event=ping\b/g) ?? []).length };
};

type RawPost = { isPing: boolean; isControl: boolean; rawBody: Uint8Array; bodyText: string; headers: Headers; traceKind: string; sessionId: string; parsed: { maxOutputTokens?: number; tools?: unknown[] } };

async function parseRawPost(request: Request): Promise<RawPost | Response> {
  const rawBody = new Uint8Array(await request.arrayBuffer()), bodyText = new TextDecoder().decode(rawBody);
  if (bodyText.includes('"permission_decision"')) return fakeGatewayPermissionDecision("clear");
  if (bodyText.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
  const parsed = JSON.parse(bodyText) as RawPost["parsed"], headers = new Headers(request.headers);
  return { isPing: parsed.maxOutputTokens === 1, isControl: bearer(headers) === CONTROL_KEY, rawBody, bodyText, headers, traceKind: headers.get("x-ai-trace-kind") ?? "", sessionId: headers.get("x-session-id") ?? "", parsed };
}

function startCustomWarmingGateway(
  onPost: (request: Request) => Promise<Response> | Response,
  options: { models?: FakeGatewayModel[]; controlPings?: () => Array<{ body: string }> } = {},
) {
  const pending = new Set<() => void>();
  let modelsFetched = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0, idleTimeout: 0, maxRequestBodySize: 256 * MIB,
    fetch: (request) => untilStopped(pending, (async () => {
      const path = new URL(request.url).pathname;
      if (request.method === "GET" && path === "/coding-agent/v1/models") { modelsFetched += 1; return Response.json({ data: options.models ?? CATALOG }); }
      if (request.method === "GET" && path === "/coding-agent/v1/credits") return Response.json({ balance: "100.00", total_used: "0.00" });
      return request.method === "POST" ? onPost(request) : new Response("not found", { status: 404 });
    })(), "custom warming gateway stopped"),
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    host: { baseUrl, chatUrl: `${baseUrl}/v4/ai/language-model`, stop: () => { server.stop(true); endPending(pending); } },
    modelsFetched: () => modelsFetched,
    controlPings: options.controlPings ?? (() => []),
  } as unknown as ReturnType<typeof startWarmingGateway> & { modelsFetched: () => number };
}

// Rewrites only the top-level "maxOutputTokens" value in `raw` to `1` (or appends it before `}`).
function expectedPingBodyBytes(raw: Uint8Array): Uint8Array {
  const n = raw.length, dec = new TextDecoder();
  let i = 0, members = 0, valueRange: [number, number] | null = null;
  const ws = () => { while (i < n && (raw[i] === 32 || raw[i] === 9 || raw[i] === 10 || raw[i] === 13)) i += 1; };
  const str = (): string => {
    const start = i++;
    while (i < n) {
      const b = raw[i++]!;
      if (b === 92) i += 1;
      else if (b === 34) return JSON.parse(dec.decode(raw.subarray(start, i))) as string;
    }
    throw new Error("unterminated JSON string");
  };
  const val = () => {
    ws();
    const b = raw[i]!;
    if (b === 34) { str(); return; }
    if (b === 123 || b === 91) {
      let depth = 0;
      while (i < n) {
        const c = raw[i]!;
        if (c === 34) { str(); continue; }
        i += 1;
        if (c === 123 || c === 91) depth += 1;
        else if ((c === 125 || c === 93) && --depth === 0) return;
      }
      throw new Error("unterminated JSON container");
    }
    while (i < n && ![44, 125, 93, 32, 9, 10, 13].includes(raw[i]!)) i += 1;
  };
  ws();
  if (raw[i++] !== 123) throw new Error("expected top-level JSON object");
  for (ws(); i < n && raw[i] !== 125; ws()) {
    if (members++ > 0) { if (raw[i++] !== 44) throw new Error("expected ','"); ws(); }
    const key = str();
    ws();
    if (raw[i++] !== 58) throw new Error("expected ':'");
    ws();
    const start = i;
    val();
    if (key === "maxOutputTokens") valueRange = [start, i];
  }
  const [s, e, ins] = valueRange ? [valueRange[0], valueRange[1], "1"] : [i, i, `${members ? "," : ""}"maxOutputTokens":1`];
  return Buffer.concat([raw.subarray(0, s), Buffer.from(ins), raw.subarray(e)]);
}

const waitForScrollbackMatch = (session: TmuxSession, match: (plain: string) => boolean) =>
  session.waitForScrollbackEscapes((raw) => match(withoutEscapes(raw)), TIMEOUT);
const scrollbackCount = async (session: TmuxSession, needle: string) =>
  withoutEscapes(await session.captureFullScrollbackEscapes()).split(needle).length - 1;

async function runMemorySession(opts: {
  traceName: string;
  finalLimitMiB: number;
  peakLimitMiB: number;
  onPost: (request: Request, meta: Awaited<ReturnType<typeof consumeRequestMetadata>>) => Response;
  drive: (ctx: { home: string; session: TmuxSession; watchdog: ReturnType<typeof createMemoryWatchdog>; tracePath: string }) => Promise<string>;
}) {
  const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL }, max_agent_steps: 0, cache_warming: true });
  const tracePath = join(subj.home, opts.traceName);
  let pings = 0;
  const gw = startCustomWarmingGateway(async (request) => {
    const meta = await consumeRequestMetadata(request);
    if (meta.isPing) { pings += 1; return warmingReply(true); }
    return opts.onPost(request, meta);
  }, { models: MEMORY_CATALOG });
  let session: TmuxSession | null = null;
  let watchdog: ReturnType<typeof createMemoryWatchdog> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      AI_GATEWAY_API_KEY: SUBJECT_KEY, FX_MODEL: WARM_MODEL, FX_TEST_CACHE_WARMING_TTL_MS: undefined,
      FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "cache_warming",
    });
    await waitUntil(() => gw.modelsFetched() > 0, "models catalog fetch", TIMEOUT);
    watchdog = createMemoryWatchdog(session.processPid());
    const extraDiag = await opts.drive({ home: subj.home, session, watchdog, tracePath });
    const mem = watchdog.summary();
    const diag = `mem=${JSON.stringify(mem)} trace=${JSON.stringify(traceSummary(tracePath))} pings=${pings} ${extraDiag} tracePath=${tracePath}`;
    await session.sendText("/quit");
    await waitUntil(() => session!.paneStatus().dead, "fx exit after /quit", TIMEOUT);
    expect(session.paneStatus(), diag).toEqual({ dead: true, status: 0 });
    expect(pings, diag).toBe(0);
    expect(mem.aborted, diag).toBe(false);
    if (!IS_TSAN) {
      expect(mem.finalRssMiB, diag).toBeLessThanOrEqual(opts.finalLimitMiB);
      expect(mem.peakRssMiB, diag).toBeLessThanOrEqual(opts.peakLimitMiB);
    }
  } finally {
    watchdog?.stop();
    await session?.kill();
    runTeardownSync([["gateway.stop", () => gw.host.stop()], ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)]]);
  }
}

tmuxTest("cache warming stays bounded across 10 images and 50 shell steps", async () => {
  const imageCount = 10, shellCount = 50;
  let mainReqs = 0, maxReqBytes = 0;
  await runMemorySession({
    traceName: "cache-warming-mem.trace.log",
    finalLimitMiB: CHAT_A_FINAL_LIMIT_MIB,
    peakLimitMiB: CHAT_A_PEAK_LIMIT_MIB,
    onPost: (_req, meta) => {
      maxReqBytes = Math.max(maxReqBytes, meta.totalBytes);
      if (++mainReqs <= imageCount) return warmingReply(false, `MEM_IMG_OK_${mainReqs}`);
      const step = mainReqs - imageCount;
      return step <= shellCount ? shellTool(`mem_sh_${step}`, make256KiBShell(`P${String(step).padStart(3, "0")}`)) : warmingReply(false, "MEM_SHELLS_DONE");
    },
    drive: async ({ home, session, watchdog, tracePath }) => {
      const imgs = writeDeterministicPngs(join(home, "imgs"), "shot", imageCount, 1);
      for (let i = 0; i < imageCount; i++) {
        await session.sendText(`/image ${imgs[i]}`);
        await session.waitForText(`attached image: shot_${String(i).padStart(2, "0")}.png`, TIMEOUT);
        await session.sendText(`MEM_IMG_${i + 1}`);
        await session.waitForReplyAndTurnEnd(`MEM_IMG_OK_${i + 1}`, 60_000);
        watchdog.poll();
        expect(watchdog.aborted(), `aborted past 3 GiB at image ${i + 1} (trace=${tracePath})`).toBe(false);
      }
      await session.sendText("MEM_SHELLS");
      await session.waitForReplyAndTurnEnd("MEM_SHELLS_DONE", 240_000);
      await waitUntil(() => traceSummary(tracePath).armed >= imageCount + shellCount + 1, "all warmer arms traced", 15_000);
      return `reqs=${mainReqs} maxReqMiB=${toMiB(maxReqBytes)}`;
    },
  });
}, 300_000);

tmuxTest("cache warming stays bounded across concurrent subagent sessions", async () => {
  const subCount = 3, imgsPerSub = 2, shellsPerSub = 20;
  const subSteps = new Map<string, number>();
  let mainReqs = 0, subDone = 0;
  let imgs: string[] = [];
  await runMemorySession({
    traceName: "cache-warming-sub-mem.trace.log",
    finalLimitMiB: CHAT_B_FINAL_LIMIT_MIB,
    peakLimitMiB: CHAT_B_PEAK_LIMIT_MIB,
    onPost: (request, meta) => {
      if (meta.isSubagent) {
        const sid = request.headers.get("x-session-id") ?? `sub_${subSteps.size}`;
        const n = (subSteps.get(sid) ?? 0) + 1;
        subSteps.set(sid, n);
        if (n <= imgsPerSub) return fakeGatewayToolCall(`ri_${sid.slice(-6)}_${n}`, "read_file", { path: imgs[n - 1]! });
        const step = n - imgsPerSub;
        if (step <= shellsPerSub) return shellTool(`ss_${sid.slice(-6)}_${step}`, make256KiBShell(`S${String(step).padStart(3, "0")}`));
        return warmingReply(false, `SUB_MEM_DONE_${++subDone}`);
      }
      if (++mainReqs === 1) {
        return fakeGatewaySse([
          ...Array.from({ length: subCount }, (_, idx) => ({ type: "tool-call", toolCallId: `spawn_mem_${idx + 1}`, toolName: "subagent", input: { request: { action: "message", agent: `worker${idx + 1}`, message: `Run batch ${idx + 1}.` } } })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 12_000, noCache: 1_000, cacheRead: 2_000, cacheWrite: 9_000 }, outputTokens: { total: 16 } } },
        ]);
      }
      return warmingReply(false, `MAIN_MEM_OK_${mainReqs}`);
    },
    drive: async ({ home, session, tracePath }) => {
      const stepsPerSub = imgsPerSub + shellsPerSub + 1;
      const minArms = 1 + subCount * stepsPerSub;
      imgs = writeDeterministicPngs(join(home, "imgs"), "sub", imgsPerSub, 100);
      await session.sendText("SPAWN_MEM_SUBS");
      await waitUntil(() => subDone >= subCount && traceSummary(tracePath).armed >= minArms, "all subagents finished and warmers armed", 120_000);
      expect(mainReqs).toBeGreaterThanOrEqual(1);
      expect(subSteps.size).toBe(subCount);
      for (const count of subSteps.values()) expect(count).toBe(stepsPerSub);
      expect(traceSummary(tracePath).armed).toBeGreaterThanOrEqual(minArms);
      return `subs=${subSteps.size} mainReqs=${mainReqs}`;
    },
  });
}, 180_000);

// Logout and model-change suppression are covered above; this verifies wire
// fidelity (body bytes + auth/team/model/trace headers) and new-step suppression.
tmuxTest("due ping matches last request body byte-for-byte except maxOutputTokens and carries exact headers", async () => {
  const ttlMs = 3_000;
  const issuer = startTeamIssuer(), records: RawPost[] = [];
  const turnTwo = { stream: null as ReturnType<typeof createHeldSseStream> | null, arrived: false };
  const gw = startCustomWarmingGateway(async (request) => {
    const rec = await parseRawPost(request);
    if (rec instanceof Response) return rec;
    records.push(rec);
    if (rec.isControl) return rec.isPing ? warmingReply(true) : warmingReply(false, rec.bodyText.match(/CTRL_TICK_(\d+)/g)?.at(-1)?.replace("CTRL_TICK_", "CTRL_DONE_") ?? "CTRL_DONE");
    if (rec.isPing) return warmingReply(true);
    if (rec.traceKind === "subagent" || rec.bodyText.includes("You are the subagent")) return warmingReply(false, "FID_CHILD_DONE");
    if (rec.bodyText.includes("FID_TURN_THREE")) return warmingReply(false, "FID_THREE_DONE");
    if (rec.bodyText.includes("FID_TURN_TWO")) { turnTwo.arrived = true; turnTwo.stream = createHeldSseStream(); return turnTwo.stream.response; }
    if (rec.bodyText.includes('"fid_delegate_call"')) return warmingReply(false, "FID_MAIN_DONE");
    return fakeGatewayToolCall("fid_delegate_call", "subagent", { request: { action: "message", agent: "worker", message: 'Echo "maxOutputTokens":9 and FID_CHILD_DONE.' } });
  }, { controlPings: () => records.filter((r) => r.isControl && r.isPing).map((r) => ({ body: r.bodyText })) });
  const subj = makeWorkspaceHome({ provider: "gateway", credential_source: "fx_login", models: { gateway: WARM_MODEL } });
  const tracePath = join(subj.home, "fidelity.trace.log");
  seedFxLogin(subj.home, issuer.url, "tok-fidelity-access", "tok-fidelity-refresh");
  let session: TmuxSession | null = null, control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      FX_TEST_CACHE_WARMING_TTL_MS: String(ttlMs), FX_TEST_OAUTH_ISSUER_URL: issuer.url, FX_OAUTH_CLIENT_ID: CLIENT_ID,
      FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "cache_warming",
    });
    control = await startControlClock(gw, ttlMs);
    await session.sendText('check "maxOutputTokens":9 FID_TURN_ONE');
    await session.waitForReplyAndTurnEnd("FID_MAIN_DONE", TIMEOUT);
    const pings = (kind?: string) => records.filter((r) => !r.isControl && r.isPing && (!kind || r.traceKind === kind));
    const reqs = (kind: string) => records.filter((r) => !r.isControl && !r.isPing && r.traceKind === kind);
    await waitUntil(() => pings("main").length > 0 && pings("subagent").length > 0, `fidelity pings (trace=${tracePath})`, ttlMs * 6);
    for (const kind of ["main", "subagent"] as const) {
      const ping = pings(kind)[0]!, last = reqs(kind).at(-1)!;
      expect(Buffer.compare(ping.rawBody, expectedPingBodyBytes(last.rawBody)), `${kind} ping bytes`).toBe(0);
      expect({ auth: ping.headers.get("authorization"), team: ping.headers.get("x-vercel-ai-gateway-team"), model: ping.headers.get("ai-language-model-id"), sid: ping.sessionId, kind: ping.traceKind, parent: ping.headers.get("x-ai-parent-trace-id") })
        .toEqual({ auth: "Bearer tok-fidelity-access", team: TEAM_ALPHA.id, model: WARM_MODEL, sid: last.sessionId, kind, parent: last.headers.get("x-ai-parent-trace-id") });
      expect(ping.sessionId.length).toBeGreaterThan(0);
      if (kind === "subagent") expect(ping.headers.get("x-ai-parent-trace-id") ?? "").not.toBe("");
    }
    const beforeTwo = pings("main").length;
    await session.sendText("FID_TURN_TWO");
    await waitUntil(() => turnTwo.arrived, "held turn two request", TIMEOUT);
    const atHold = pings("main").length;
    expect(atHold - beforeTwo).toBeLessThanOrEqual(1);
    await control.waitForPings(1);
    expect(pings("main").length, `no main ping while turn two runs (trace=${tracePath})`).toBe(atHold);
    finishHeld(turnTwo.stream!, "FID_TWO_DONE");
    await session.waitForReplyAndTurnEnd("FID_TWO_DONE", TIMEOUT);
    const beforeThree = pings("main").length;
    await session.sendText("FID_TURN_THREE");
    await session.waitForReplyAndTurnEnd("FID_THREE_DONE", TIMEOUT);
    await waitUntil(() => pings("main").length > beforeThree, `post-turn-three main ping (trace=${tracePath})`, ttlMs * 6);
    const postPing = pings("main").at(-1)!;
    expect(postPing.bodyText).toContain("FID_TURN_THREE");
    expect(Buffer.compare(postPing.rawBody, expectedPingBodyBytes(reqs("main").at(-1)!.rawBody))).toBe(0);
  } finally {
    turnTwo.stream?.close();
    await session?.kill();
    await control?.close();
    runTeardownSync([["gateway.stop", () => gw.host.stop()], ["issuer.stop", () => issuer.stop()], ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)]]);
  }
}, 90_000);

tmuxTest("in-flight ping does not block a new step or break warming of the new step", async () => {
  const ttlMs = 2_000, records: RawPost[] = [];
  const hold = { arrived: false, aborted: false, first: false, release: () => {} };
  const heldPromise = new Promise<Response>((resolve) => { hold.release = () => resolve(new Response("stale ping failure", { status: 500 })); });
  const gw = startCustomWarmingGateway(async (request) => {
    const rec = await parseRawPost(request);
    if (rec instanceof Response) return rec;
    records.push(rec);
    if (rec.isPing && !hold.first) {
      hold.first = hold.arrived = true;
      request.signal.addEventListener("abort", () => { hold.aborted = true; hold.release(); }, { once: true });
      return heldPromise;
    }
    return rec.isPing ? warmingReply(true) : warmingReply(false, rec.bodyText.includes("OVERLAP_STEP_TWO") ? "OVERLAP_TWO_DONE" : "OVERLAP_ONE_DONE");
  });
  const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
  const tracePath = join(subj.home, "overlap.trace.log");
  let session: TmuxSession | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      AI_GATEWAY_API_KEY: SUBJECT_KEY, FX_MODEL: WARM_MODEL, FX_TEST_CACHE_WARMING_TTL_MS: String(ttlMs),
      FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "cache_warming",
    });
    await session.sendText("OVERLAP_STEP_ONE");
    await session.waitForReplyAndTurnEnd("OVERLAP_ONE_DONE", TIMEOUT);
    await waitUntil(() => hold.arrived, `first ping in flight (trace=${tracePath})`, ttlMs * 6);
    const pingsBeforeTwo = records.filter((r) => r.isPing).length;
    await session.sendText("OVERLAP_STEP_TWO");
    await session.waitForReplyAndTurnEnd("OVERLAP_TWO_DONE", TIMEOUT);
    if (!hold.aborted) hold.release();
    await waitUntil(() => records.slice(pingsBeforeTwo).some((r) => r.isPing && r.bodyText.includes("OVERLAP_STEP_TWO")), `step two ping (trace=${tracePath})`, ttlMs * 6);
    expect(records.filter((r) => r.isPing && !r.bodyText.includes("OVERLAP_STEP_TWO")).length).toBe(1);
    expect(Buffer.compare(records.filter((r) => r.isPing && r.bodyText.includes("OVERLAP_STEP_TWO")).at(-1)!.rawBody, expectedPingBodyBytes(records.filter((r) => !r.isPing).at(-1)!.rawBody))).toBe(0);
  } finally {
    hold.release();
    await session?.kill();
    runTeardownSync([["gateway.stop", () => gw.host.stop()], ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)]]);
  }
}, 60_000);

tmuxTest("seeded sequence of steps, pings, cancels, model changes, compaction, and close stays healthy", async () => {
  const seed = 0x51a7c0de, ttlMs = 1_200, rng = makeXorshift32(seed), history: string[] = [];
  const fuzzCatalog: FakeGatewayModel[] = [{ id: WARM_MODEL, type: "language", owned_by: "anthropic", tags: ["explicit-caching", "tool-use"], context_window: 1_000_000, max_tokens: 64_000, pricing: { input: "0.003", output: "0.015" } }, CATALOG[1]!];
  let totalPings = 0, altModelPings = 0, compactSeq = 0;
  const cancel = { marker: null as string | null, arrived: false, aborted: false, release: () => {} };
  const gw = startCustomWarmingGateway(async (request) => {
    const rec = await parseRawPost(request);
    if (rec instanceof Response) return rec;
    if (rec.isPing) { totalPings += 1; if (rec.headers.get("ai-language-model-id") === ALT_MODEL) altModelPings += 1; return warmingReply(true); }
    if (rec.traceKind === "compaction" || !rec.parsed.tools?.length || rec.bodyText.includes("compaction summary")) return warmingReply(false, `FUZZ_SUMMARY_${++compactSeq}`);
    if (cancel.marker && rec.bodyText.includes(cancel.marker) && !cancel.arrived) {
      cancel.arrived = true;
      return new Promise<Response>((resolve) => {
        cancel.release = () => resolve(new Response("cancelled", { status: 499 }));
        request.signal.addEventListener("abort", () => { cancel.aborted = true; cancel.release(); }, { once: true });
      });
    }
    const latest = [...rec.bodyText.matchAll(/FUZZ_(STEP|TOOL)_(\d+)/g)].at(-1);
    if (latest?.[1] === "TOOL") return rec.bodyText.includes(`"fuzz_sh_${latest[2]}"`) ? warmingReply(false, `FUZZ_DONE_T${latest[2]}`) : shellTool(`fuzz_sh_${latest[2]}`, `echo fuzz_ok_${latest[2]}`, 15_000);
    return warmingReply(false, latest ? `FUZZ_DONE_S${latest[2]}` : "FUZZ_DONE_OTHER");
  }, { models: fuzzCatalog });
  const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL }, max_agent_steps: 0 });
  const tracePath = join(subj.home, "fuzz.trace.log");
  const actions = ["step", "tool_step", "due_ping", "cancel", "model_change", "compact"] as const;
  let session: TmuxSession | null = null, watchdog: ReturnType<typeof createMemoryWatchdog> | null = null;
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      AI_GATEWAY_API_KEY: SUBJECT_KEY, FX_TEST_CACHE_WARMING_TTL_MS: String(ttlMs), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "cache_warming",
    });
    watchdog = createMemoryWatchdog(session.processPid());
    let currentModel = WARM_MODEL, armedSinceStep = false, pingsSinceArm = 0;
    const schedule = ["step", ...Array.from({ length: 15 }, () => actions[rng() % actions.length]!)] as Array<(typeof actions)[number]>;
    for (let i = 0; i < schedule.length; i++) {
      const action = schedule[i] === "due_ping" && (!armedSinceStep || currentModel !== WARM_MODEL || pingsSinceArm >= 4) ? "step" : schedule[i]!;
      history.push(`${i}:${action}`);
      if (action === "step" || action === "tool_step") {
        await session.sendText(`FUZZ_${action === "step" ? "STEP" : "TOOL"}_${i}`);
        await session.waitForReplyAndTurnEnd(`FUZZ_DONE_${action === "step" ? "S" : "T"}${i}`, TIMEOUT);
        armedSinceStep = currentModel === WARM_MODEL;
        pingsSinceArm = 0;
      } else if (action === "due_ping") {
        const before = totalPings;
        await waitUntil(() => totalPings > before, `fuzz ping at ${i}`, ttlMs * 6);
        pingsSinceArm += totalPings - before;
      } else if (action === "cancel") {
        Object.assign(cancel, { marker: `FUZZ_CANCEL_${i}`, arrived: false, aborted: false, release: () => {} });
        await session.sendText(cancel.marker!);
        await waitUntil(() => cancel.arrived, `fuzz cancel request ${i}`, TIMEOUT);
        await session.waitForPane((p) => !turnSettled(p), TIMEOUT);
        await session.sendKeys("C-c");
        await waitUntil(() => cancel.aborted, `fuzz cancel abort ${i}`, TIMEOUT);
        cancel.release();
        await session.waitForPane(turnSettled, TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        cancel.marker = null;
        armedSinceStep = false;
      } else if (action === "model_change") {
        const nextModel = currentModel === WARM_MODEL ? ALT_MODEL : WARM_MODEL, needle = `Switched to ${nextModel}`;
        const prev = await scrollbackCount(session, needle);
        await session.sendText(`/model ${nextModel}`);
        await waitForScrollbackMatch(session, (s) => s.split(needle).length - 1 > prev);
        await session.waitForComposer(TIMEOUT);
        currentModel = nextModel;
        armedSinceStep = false;
      } else {
        const needle = "Context compacted", noCtx = "No context to compact.", confirm = "This compaction will happen locally";
        const prev = await scrollbackCount(session, needle), prevNoCtx = await scrollbackCount(session, noCtx), prevConfirm = await scrollbackCount(session, confirm);
        const done = (s: string) => s.split(noCtx).length - 1 > prevNoCtx || s.split(needle).length - 1 > prev;
        await session.sendText("/compact");
        const first = withoutEscapes(await waitForScrollbackMatch(session, (s) => s.split(confirm).length - 1 > prevConfirm || done(s)));
        if (first.split(confirm).length - 1 > prevConfirm) {
          await session.sendKeys("Enter");
          await waitForScrollbackMatch(session, done);
        }
        await session.waitForPane(turnSettled, TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        compactSeq += 1;
        armedSinceStep = false;
      }
      watchdog.poll();
      expect(watchdog.aborted(), `fuzz OOM seed=0x${seed.toString(16)} history=${history.join(",")}`).toBe(false);
      expect(session.paneStatus(), `fuzz crash seed=0x${seed.toString(16)} history=${history.join(",")}`).toEqual({ dead: false, status: null });
    }
    const mem = watchdog.summary();
    const diag = `seed=0x${seed.toString(16)} history=${history.join(",")} mem=${JSON.stringify(mem)} pings=${totalPings} altPings=${altModelPings} compacts=${compactSeq} tracePath=${tracePath}`;
    await session.sendText("/quit");
    await waitUntil(() => session!.paneStatus().dead, `fuzz exit (${diag})`, TIMEOUT);
    expect(session.paneStatus(), diag).toEqual({ dead: true, status: 0 });
    expect(altModelPings, diag).toBe(0);
    expect(totalPings, diag).toBeGreaterThanOrEqual(1);
    for (const kind of [":cancel", ":model_change", ":compact"]) expect(history.some((h) => h.endsWith(kind)), diag).toBe(true);
    if (!IS_TSAN) expect(mem.peakRssMiB, diag).toBeLessThanOrEqual(FUZZ_PEAK_LIMIT_MIB);
  } finally {
    cancel.release();
    await session?.kill();
    watchdog?.stop();
    runTeardownSync([["gateway.stop", () => gw.host.stop()], ["cleanup subject", () => cleanupIsolatedTestHome(subj.home)]]);
  }
}, 120_000);

type ProviderTraceCounts = { swap: number; free: number; snap: number; lease: number };

const PROVIDER_SWAP_RE =
  /\[provider\] event=selection\.swap v=1 target=(app|preferences) gen=(\d+) synced=true atomic=true$/;
const PROVIDER_FREE_RE =
  /\[provider\] event=selection\.free v=1 target=(app|preferences) gen=(\d+) synced=true after_swap=true$/;
const PROVIDER_SNAP_RE =
  /\[provider\] event=selection\.snapshot v=1 source=live locked=true owned=true reads=1$/;
const PROVIDER_LEASE_RE =
  /\[provider\] event=selection\.lease_apply v=1 child=false web_search=true source=snapshot$/;

function holdShellCommand(started: string, go: string): string {
  return [
    `: > ${JSON.stringify(started)}`,
    "i=0",
    `while [ ! -f ${JSON.stringify(go)} ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done`,
  ].join("; ");
}

function readTraceSlice(tracePath: string, start: number): { sliced: string; diag: string } {
  const sliced = (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "").slice(start);
  return { sliced, diag: `trace=${tracePath}\n${sliced}` };
}

function expectOrderedProviderTrace(tracePath: string, start: number, min: ProviderTraceCounts): void {
  const { sliced, diag } = readTraceSlice(tracePath, start);
  for (const forbidden of [WARM_MODEL, ALT_MODEL, SUBJECT_KEY]) {
    expect(sliced, diag).not.toContain(forbidden);
  }
  const seen = new Set<string>();
  const counts: ProviderTraceCounts = { swap: 0, free: 0, snap: 0, lease: 0 };
  for (const line of sliced.split("\n")) {
    if (!line.includes("[provider] event=selection.")) continue;
    const swap = line.match(PROVIDER_SWAP_RE);
    if (swap) {
      const key = `${swap[1]}:${swap[2]}`;
      expect(seen.has(key), diag).toBe(false);
      seen.add(key);
      counts.swap += 1;
      continue;
    }
    const free = line.match(PROVIDER_FREE_RE);
    if (free) {
      expect(seen.delete(`${free[1]}:${free[2]}`), diag).toBe(true);
      counts.free += 1;
      continue;
    }
    if (PROVIDER_SNAP_RE.test(line)) {
      counts.snap += 1;
    } else if (PROVIDER_LEASE_RE.test(line)) {
      counts.lease += 1;
    } else {
      expect(false, `unexpected: ${line}\n${diag}`).toBe(true);
    }
  }
  const summary = `${JSON.stringify(counts)} min=${JSON.stringify(min)}\n${diag}`;
  expect(counts.swap, summary).toBeGreaterThanOrEqual(min.swap);
  expect(counts.free, summary).toBeGreaterThanOrEqual(min.free);
  expect(counts.snap, summary).toBeGreaterThanOrEqual(min.snap);
  expect(counts.lease, summary).toBeGreaterThanOrEqual(min.lease);
}

tmuxTest("mid-tool /model switch applies to next turn with ordered provider trace", async () => {
  const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
  const started = join(subj.workspace, "tool-started");
  const go = join(subj.workspace, "go");
  const tracePath = join(subj.home, "provider-sync.trace.log");
  let issued = false;
  let session: TmuxSession | null = null;
  const gw = startWarmingGateway({
    onSubjectTurn: (rec) => {
      if (!issued && rec.body.includes("TOOL_TURN_PROMPT")) {
        issued = true;
        return shellTool("hold_1", holdShellCommand(started, go));
      }
      return warmingReply(false, rec.body.includes("SECOND_TURN_PROMPT") ? "SECOND_TURN_DONE" : "TOOL_TURN_DONE");
    },
  });
  try {
    session = await launchTui(subj.home, subj.workspace, gw, {
      AI_GATEWAY_API_KEY: SUBJECT_KEY,
      FX_TEST_CACHE_WARMING_TTL_MS: "600000",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "provider",
    });
    const traceStart = existsSync(tracePath) ? readFileSync(tracePath, "utf8").length : 0;
    await session.sendText("TOOL_TURN_PROMPT");
    await waitUntil(() => existsSync(started), `shell tool started (trace=${tracePath})`, TIMEOUT);
    await session.sendText(`/model ${ALT_MODEL}`);
    await session.waitForText(`Next turn will use ${ALT_MODEL}`, TIMEOUT);
    writeFileSync(go, "1");
    await session.waitForReplyAndTurnEnd("TOOL_TURN_DONE", TIMEOUT);
    await session.sendText("SECOND_TURN_PROMPT");
    await session.waitForReplyAndTurnEnd("SECOND_TURN_DONE", TIMEOUT);
    await session.sendText("/quit");
    await waitUntil(() => session!.paneStatus().dead, `clean exit (trace=${tracePath})`, TIMEOUT);

    const { diag } = readTraceSlice(tracePath, traceStart);
    expect(session.paneStatus(), diag).toEqual({ dead: true, status: 0 });
    expect(gw.records.filter((r) => !r.isPing).map((r) => r.model), diag).toEqual([
      WARM_MODEL,
      WARM_MODEL,
      ALT_MODEL,
    ]);
    expectOrderedProviderTrace(tracePath, traceStart, { swap: 1, free: 1, snap: 1, lease: 1 });
  } finally {
    if (existsSync(subj.workspace)) writeFileSync(go, "1");
    await session?.kill();
    runTeardownSync([
      ["gateway.stop", () => gw.host.stop()],
      ["cleanup", () => cleanupIsolatedTestHome(subj.home)],
    ]);
  }
}, 60_000);

tmuxTest(
  "provider selection sync: seeded random mid-tool model and setting changes preserve ordered trace",
  async () => {
    const seeds = [
      0x7c3e9a11, 0x1b4f20c3, 0x9e21a4d5, 0x3a8c5f07, 0xd402b8e9,
      0x56a1c31b, 0x8f74d20d, 0x2c90e63f, 0xe15b7941, 0x47d38163,
      0xa90c4e85, 0x6128f7a7, 0xc36e19c9, 0x0589b3eb, 0xb74d6c0d,
      0x79e2052f, 0x3b17a851, 0xfd5c3b73, 0x8194e095, 0x43ca83b7,
    ] as const;
    const runSeed = async (seed: number) => {
      const hex = seed.toString(16).padStart(8, "0");
      const nextRand = makeXorshift32(seed);
      const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
      const started = join(subj.workspace, "tool-started");
      const go = join(subj.workspace, "go");
      const tracePath = join(subj.home, "provider-sync-fuzz.trace.log");
      let issued = false;
      let session: TmuxSession | null = null;
      const history: string[] = [];
      const gw = startWarmingGateway({
        onSubjectTurn: (rec) => {
          if (!issued && rec.body.includes("TOOL_TURN_PROMPT")) {
            issued = true;
            return shellTool("fuzz_1", holdShellCommand(started, go));
          }
          return warmingReply(false, rec.body.includes("SECOND_TURN_PROMPT") ? "SECOND_TURN_DONE" : "TOOL_TURN_DONE");
        },
      });
      try {
        session = await launchTui(subj.home, subj.workspace, gw, {
          AI_GATEWAY_API_KEY: SUBJECT_KEY,
          FX_TEST_CACHE_WARMING_TTL_MS: "600000",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "provider",
        });
        const traceStart = existsSync(tracePath) ? readFileSync(tracePath, "utf8").length : 0;
        await session.sendText("TOOL_TURN_PROMPT");
        await waitUntil(() => existsSync(started), `shell tool started (trace=${tracePath})`, TIMEOUT);

        let expectedModel = WARM_MODEL;
        for (let step = 0; step < 6; step += 1) {
          const switchToAlt = {
            command: `/model ${ALT_MODEL}`,
            needle: `Next turn will use ${ALT_MODEL}`,
            model: ALT_MODEL,
          };
          // WARM_MODEL has reasoning_options and fast_options in CATALOG, so pass default normal
          // to apply without opening the inline effort/speed picker columns.
          const switchToWarm = {
            command: `/model ${WARM_MODEL} default normal`,
            needle: `Next turn will use ${WARM_MODEL}`,
            model: WARM_MODEL,
          };
          // Only WARM_MODEL declares reasoning_options in CATALOG; alternate /model so every step switches.
          const actions =
            step === 0
              ? [switchToAlt]
              : expectedModel === WARM_MODEL
                ? [
                    switchToAlt,
                    {
                      command: "/effort low",
                      needle: `Next turn will use reasoning effort low for ${WARM_MODEL}`,
                      model: WARM_MODEL,
                    },
                    {
                      command: "/effort auto",
                      needle: `Next turn will use reasoning effort default for ${WARM_MODEL}`,
                      model: WARM_MODEL,
                    },
                  ]
                : [switchToWarm];
          const chosen = actions.length === 1 ? actions[0]! : actions[nextRand() % actions.length]!;
          const before = await scrollbackCount(session, chosen.needle);
          await session.sendText(chosen.command);
          await waitForScrollbackMatch(session, (plain) => plain.split(chosen.needle).length - 1 > before);
          await session.waitForComposer(TIMEOUT);
          expectedModel = chosen.model;
          history.push(chosen.command);
        }

        writeFileSync(go, "1");
        await session.waitForReplyAndTurnEnd("TOOL_TURN_DONE", TIMEOUT);
        await session.sendText("SECOND_TURN_PROMPT");
        await session.waitForReplyAndTurnEnd("SECOND_TURN_DONE", TIMEOUT);
        await session.sendText("/quit");
        await waitUntil(() => session!.paneStatus().dead, `clean exit (trace=${tracePath})`, TIMEOUT);

        const { diag } = readTraceSlice(tracePath, traceStart);
        const summary = `seed=0x${hex} history=${history.join(",")} ${diag}`;
        expect(session.paneStatus(), summary).toEqual({ dead: true, status: 0 });
        expect(gw.records.filter((r) => !r.isPing).map((r) => r.model), summary).toEqual([
          WARM_MODEL,
          WARM_MODEL,
          expectedModel,
        ]);
        expectOrderedProviderTrace(tracePath, traceStart, { swap: 1, free: 1, snap: 1, lease: 1 });
      } catch (err) {
        throw new Error(
          `seed=0x${hex} history=${history.join(",")}\n${err instanceof Error ? err.message : String(err)}`,
          { cause: err },
        );
      } finally {
        if (existsSync(subj.workspace)) writeFileSync(go, "1");
        await session?.kill();
        runTeardownSync([
          ["gateway.stop", () => gw.host.stop()],
          ["cleanup", () => cleanupIsolatedTestHome(subj.home)],
        ]);
      }
    };
    for (let i = 0; i < seeds.length; i += 4) {
      await Promise.all(seeds.slice(i, i + 4).map(runSeed));
    }
  },
  240_000,
);

const contentFilterSse = (usage?: Record<string, unknown>) =>
  fakeGatewaySse([
    {
      type: "finish",
      finishReason: { unified: "content-filter", raw: "content_filter" },
      ...(usage ? { usage } : {}),
    },
  ]);

const cyberPolicySse = () =>
  fakeGatewaySse([
    {
      type: "error",
      error: {
        code: "cyber_policy",
        message: "This content was flagged for possible cybersecurity risk.",
        statusCode: 400,
      },
    },
    { type: "finish", finishReason: { unified: "error" } },
  ]);

const http400Response = () =>
  new Response(
    JSON.stringify({ error: { message: "unsupported parameter", type: "invalid_request_error" } }),
    { status: 400, headers: { "content-type": "application/json" } },
  );

const http402Response = () =>
  new Response(
    JSON.stringify({ error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } }),
    { status: 402, headers: { "content-type": "application/json" } },
  );

const writeHeavyOkSse = (text: string) =>
  fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 10_000, noCache: 0, cacheRead: 0, cacheWrite: 10_000 },
        outputTokens: { total: 5 },
      },
    },
  ]);

const FILTERED_PING_USAGE = {
  inputTokens: { total: 10_000, noCache: 0, cacheRead: 8_000, cacheWrite: 2_000 },
  outputTokens: { total: 1 },
};

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function readWarmingTrace(tracePath: string) {
  const text = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
  const lines = text.split("\n").filter((line) => line.includes("[cache_warming]"));
  return {
    lines,
    diag: `trace=${tracePath}\n${lines.join("\n") || "<empty>"}`,
    count: (re: RegExp) => lines.filter((line) => re.test(line)).length,
  };
}

function expectFilteredPingTrace(tracePath: string, prefix = "") {
  const trace = readWarmingTrace(tracePath);
  const diag = prefix ? `${prefix}\n${trace.diag}` : trace.diag;
  expect(
    trace.lines.some(
      (line) =>
        /event=ping_answered\b/.test(line) &&
        /outcome=failed\b/.test(line) &&
        /read=8000\b/.test(line) &&
        /write=2000\b/.test(line) &&
        /err=content-filter\b/.test(line),
    ),
    diag,
  ).toBe(true);
  expect(trace.count(/event=stopped\b.*reason=failed\b/), diag).toBe(1);
}

tmuxTest("blocked SSE prompt does not arm or ping cache warmer", async () => {
  const subjectTtlMs = 1_000;
  const controlTtlMs = 1_400; // interval 1260ms: 2 pings >= 2.2s, 1 ping >= 1.2s
  let mode: "content_filter" | "cyber_policy" | "ok_then_ping_filtered" = "content_filter";
  const gw = startWarmingGateway({
    onSubjectTurn: () => {
      if (mode === "content_filter") return contentFilterSse();
      if (mode === "cyber_policy") return cyberPolicySse();
      return writeHeavyOkSse("TURN_ONE_OK");
    },
    onSubjectPing: () => {
      if (mode === "ok_then_ping_filtered") return contentFilterSse(FILTERED_PING_USAGE);
      return warmingReply(true);
    },
  });
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;
  const subjectTurns = (start: number) => gw.records.filter((r) => !r.isControl && !r.isPing).slice(start);

  const runCase = async (
    nextMode: typeof mode,
    body: (ctx: {
      session: TmuxSession;
      tracePath: string;
      pings: () => RecordedRequest[];
      turns: () => RecordedRequest[];
    }) => Promise<void>,
  ) => {
    mode = nextMode;
    const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
    const tracePath = join(subj.home, `${nextMode}.trace.log`);
    const pingStart = gw.subjectPings().length;
    const turnStart = gw.records.filter((r) => !r.isControl && !r.isPing).length;
    let session: TmuxSession | null = null;
    try {
      session = await launchTui(subj.home, subj.workspace, gw, {
        AI_GATEWAY_API_KEY: SUBJECT_KEY,
        FX_HOME: subj.fxDir,
        FX_MODEL: WARM_MODEL,
        FX_TEST_CACHE_WARMING_TTL_MS: String(subjectTtlMs),
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "cache_warming,agent",
      });
      await body({
        session,
        tracePath,
        pings: () => gw.subjectPingsAfter(pingStart),
        turns: () => subjectTurns(turnStart),
      });
    } finally {
      await session?.kill();
      cleanupIsolatedTestHome(subj.home);
    }
  };

  try {
    control = await startControlClock(gw, controlTtlMs);

    await runCase("content_filter", async ({ session, tracePath, pings, turns }) => {
      await session.sendText("BLOCKED_FILTER_PROMPT");
      await session.waitForPane(
        (pane) => pane.includes("Blocked by the content filter") && pane.includes("rephrase"),
        TIMEOUT,
      );
      await waitUntil(() => turns().length === 4, `4 content-filter attempts (trace=${tracePath})`, TIMEOUT);
      await control!.waitForPings(2);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Blocked by the content filter"), TIMEOUT);
      await control!.waitForPings(1);
      const trace = readWarmingTrace(tracePath);
      expect(pings(), trace.diag).toHaveLength(0);
      expect(trace.count(/event=armed\b/), trace.diag).toBe(0);
    });

    await runCase("cyber_policy", async ({ session, tracePath, pings, turns }) => {
      await session.sendText("CYBER_POLICY_PROMPT");
      await session.waitForPane(
        (pane) => pane.replace(/\s+/g, " ").includes("The provider refused the request") && turnSettled(pane),
        TIMEOUT,
      );
      expect(turns()).toHaveLength(1);
      await control!.waitForPings(2);
      const trace = readWarmingTrace(tracePath);
      expect(pings(), trace.diag).toHaveLength(0);
      expect(trace.count(/event=armed\b/), trace.diag).toBe(0);
    });

    await runCase("ok_then_ping_filtered", async ({ session, tracePath, pings }) => {
      await session.sendText("PING_FILTER_PROMPT");
      await session.waitForReplyAndTurnEnd("TURN_ONE_OK", TIMEOUT);
      await waitUntil(() => pings().length >= 1, `first warming ping (trace=${tracePath})`, TIMEOUT);
      await waitUntil(
        () => readWarmingTrace(tracePath).count(/event=ping_answered\b/) >= 1,
        `ping_answered trace (trace=${tracePath})`,
        TIMEOUT,
      );
      await control!.waitForPings(2);
      expectFilteredPingTrace(tracePath);
      expect(pings(), readWarmingTrace(tracePath).diag).toHaveLength(1);
    });
  } finally {
    await control?.close();
    gw.host.stop();
  }
}, 90_000);

tmuxTest("cache warmer blocked-prompt timing fuzz with fixed seed", async () => {
  const outcomes = [
    "content_filter",
    "cyber_policy_sse",
    "http_400",
    "http_402",
    "ok_then_ping_filtered",
    "ok_then_escape",
  ] as const;
  type Outcome = (typeof outcomes)[number];

  const rng = mulberry32(0x20261229);
  const schedule: Outcome[] = [
    ...outcomes,
    ...Array.from({ length: 14 }, () => outcomes[Math.floor(rng() * outcomes.length)]!),
  ];
  for (let i = schedule.length - 1; i > 0; i -= 1) {
    const j = Math.floor(rng() * (i + 1));
    [schedule[i], schedule[j]] = [schedule[j]!, schedule[i]!];
  }

  // cache_warmer.zig enforces FX_TEST_CACHE_WARMING_TTL_MS >= 500; 1000ms gives 50ms late headroom.
  const subjectTtlMs = 1_000;
  const controlTtlMs = 1_200;
  const ctrlGw = startWarmingGateway();
  let control: Awaited<ReturnType<typeof startControlClock>> | null = null;

  type Trial = {
    idx: number;
    outcome: Outcome;
    subj: ReturnType<typeof makeWorkspaceHome>;
    tracePath: string;
    gw: ReturnType<typeof startWarmingGateway>;
    session: TmuxSession | null;
    closeHeld: () => void;
  };

  const startTrial = async (idx: number, outcome: Outcome): Promise<Trial> => {
    const subj = makeWorkspaceHome({ provider: "gateway", models: { gateway: WARM_MODEL } });
    const tracePath = join(subj.home, `fuzz-${idx}-${outcome}.trace.log`);
    let heldStream: ReturnType<typeof createHeldSseStream> | null = null;
    const gw = startWarmingGateway({
      onSubjectTurn: () => {
        switch (outcome) {
          case "content_filter":
            return contentFilterSse();
          case "cyber_policy_sse":
            return cyberPolicySse();
          case "http_400":
            return http400Response();
          case "http_402":
            return http402Response();
          case "ok_then_ping_filtered":
            return writeHeavyOkSse(`FUZZ_OK_${idx}`);
          case "ok_then_escape": {
            heldStream = createHeldSseStream();
            heldStream.sendRaw(sseData({ type: "text-delta", id: "answer_1", delta: `FUZZ_PARTIAL_${idx}` }));
            return heldStream.response;
          }
        }
      },
      onSubjectPing: () =>
        outcome === "ok_then_ping_filtered" ? contentFilterSse(FILTERED_PING_USAGE) : warmingReply(true),
    });
    const trial: Trial = {
      idx,
      outcome,
      subj,
      tracePath,
      gw,
      session: null,
      closeHeld: () => heldStream?.close(),
    };
    try {
      trial.session = await launchTui(subj.home, subj.workspace, gw, {
        AI_GATEWAY_API_KEY: SUBJECT_KEY,
        FX_HOME: subj.fxDir,
        FX_MODEL: WARM_MODEL,
        FX_TEST_CACHE_WARMING_TTL_MS: String(subjectTtlMs),
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "cache_warming,agent",
      });
      const session = trial.session;
      await session.sendText(`FUZZ_PROMPT_${idx}`);
      switch (outcome) {
        case "content_filter":
          await session.waitForPane(
            (pane) => pane.includes("Blocked by the content filter") && pane.includes("rephrase"),
            TIMEOUT,
          );
          await waitUntil(
            () => gw.records.filter((r) => !r.isControl && !r.isPing).length === 4,
            `trial ${idx} content_filter 4 attempts`,
            TIMEOUT,
          );
          break;
        case "cyber_policy_sse":
          await session.waitForPane(
            (pane) => pane.replace(/\s+/g, " ").includes("The provider refused the request") && turnSettled(pane),
            TIMEOUT,
          );
          break;
        case "http_400":
          await session.waitForText("rejected this request", TIMEOUT);
          break;
        case "http_402":
          await session.waitForText("Out of credits", TIMEOUT);
          break;
        case "ok_then_ping_filtered":
          await session.waitForReplyAndTurnEnd(`FUZZ_OK_${idx}`, TIMEOUT);
          await waitUntil(() => gw.subjectPings().length >= 1, `trial ${idx} first ping`, TIMEOUT);
          await waitUntil(
            () => readWarmingTrace(tracePath).count(/event=ping_answered\b/) >= 1,
            `trial ${idx} ping_answered trace`,
            TIMEOUT,
          );
          break;
        case "ok_then_escape": {
          await session.waitForText(`FUZZ_PARTIAL_${idx}`, TIMEOUT);
          await session.sendKeys("Escape");
          const pane = await session.waitForPane(
            (p) => p.includes("esc again to interrupt") || turnSettled(p),
            TIMEOUT,
          );
          if (!turnSettled(pane)) {
            await session.sendKeys("Escape");
          }
          await session.waitForPane(turnSettled, TIMEOUT);
          trial.closeHeld();
          break;
        }
      }
      return trial;
    } catch (err) {
      trial.closeHeld();
      await trial.session?.kill();
      gw.host.stop();
      cleanupIsolatedTestHome(subj.home);
      throw err;
    }
  };

  try {
    control = await startControlClock(ctrlGw, controlTtlMs);
    for (let start = 0; start < schedule.length; start += 4) {
      const slice = schedule.slice(start, start + 4);
      const trials = await Promise.all(slice.map((outcome, offset) => startTrial(start + offset, outcome)));
      try {
        await control.waitForPings(2);
        const filtered = trials.filter((t) => t.outcome === "content_filter");
        if (filtered.length > 0) {
          await Promise.all(
            filtered.map(async (t) => {
              await t.session!.sendKeys("Escape");
              await t.session!.waitForPane((pane) => !pane.includes("Blocked by the content filter"), TIMEOUT);
            }),
          );
          await control.waitForPings(1);
        }
        for (const t of trials) {
          const trace = readWarmingTrace(t.tracePath);
          const diag = `trial=${t.idx} outcome=${t.outcome} schedule=${schedule.join(",")}\n${trace.diag}`;
          expect(t.session!.paneStatus().dead, diag).toBe(false);
          if (t.outcome === "ok_then_ping_filtered") {
            expect(trace.count(/event=armed\b/), diag).toBe(1);
            expectFilteredPingTrace(t.tracePath, `trial=${t.idx} outcome=${t.outcome}`);
            expect(t.gw.subjectPings(), diag).toHaveLength(1);
          } else {
            expect(t.gw.subjectPings(), diag).toHaveLength(0);
            expect(trace.count(/event=armed\b/), diag).toBe(0);
            expect(trace.count(/event=ping\b/), diag).toBe(0);
          }
        }
      } finally {
        await Promise.all(
          trials.map(async (t) => {
            t.closeHeld();
            await t.session?.kill();
            runTeardownSync([
              ["gateway.stop", () => t.gw.host.stop()],
              ["cleanup trial", () => cleanupIsolatedTestHome(t.subj.home)],
            ]);
          }),
        );
      }
    }
  } finally {
    await control?.close();
    ctrlGw.host.stop();
  }
}, 180_000);
