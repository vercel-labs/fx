import { expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runTeardownSync } from "../evals/eval-helpers";
import { completion as configuredCompletion, createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { waitForCondition } from "./fixtures/shared-helpers";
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
  type FakeGatewayModel,
} from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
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

    if (isPing) return warmingReply(true);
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
