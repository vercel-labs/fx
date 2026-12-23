// /usage in the TUI against loopback fakes for AI Gateway, ChatGPT (Codex),
// and the Grok CLI proxy. The clock is pinned so day ranges are exact.

import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv, makeSkillFixtureRoot } from "../evals/eval-helpers";
import {
  fakeGatewayFinalText,
  isComposerLine,
  isEmptyComposerLine,
  lastComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { rotateFxLogin, startFakeIssuer, writeFxLogin } from "./fx-login-fakes";
import {
  codexBreakdownBody,
  codexProfileBody,
  codexUsageBody,
  googleUsageBody,
  grokBillingBody,
  grokSettingsBody,
  type ReportRow,
  USAGE_NOW_MS,
  usageEnv,
  usageFake,
  type UsageFakeOptions,
  utcDate,
  writeChatGptLogin,
  writeGoogleLogin,
  writeGrokLogin,
  writeUsageClock,
} from "./usage-fakes";
import { bunSpawnFx } from "./fx-spawn";
import { menuShown, helpMenuShown } from "./tui-render-assertions";

const TIMEOUT = 30_000;
const TODAY = utcDate(USAGE_NOW_MS);

let session: TmuxSession | null = null;
let stop: (() => void) | null = null;

afterEach(async () => {
  await session?.kill();
  session = null;
  stop?.();
  stop = null;
});

function rows(start: string): ReportRow[] {
  if (start === TODAY) {
    return [{ model: "provider/today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
  }
  if (start === "2026-10-01") {
    return [{ model: "provider/month", request_count: 4, input_tokens: 40, output_tokens: 8, total_cost: 2 }];
  }
  return [{ model: "provider/week", request_count: 1, input_tokens: 4, output_tokens: 1, total_cost: 0.25 }];
}

function liveComposerLine(pane: string): string {
  return lastComposerLine(pane) ?? "";
}

function composerText(pane: string): string {
  return liveComposerLine(pane).trim().replace(/^(?:┃|❯|>)\s*/, "");
}

/** Sets a typed draft aside by history browsing: Up recalls `recalled` over it and Ctrl+U clears that. */
async function browseAwayFromDraft(active: TmuxSession, draft: string, recalled: string) {
  await active.sendLiteralText(draft);
  await active.waitForPane((pane) => liveComposerLine(pane).includes(draft), TIMEOUT);
  await active.sendKeys("C-a");
  await active.sendKeys("Up");
  await active.waitForPane((pane) => liveComposerLine(pane).includes(recalled), TIMEOUT);
  await active.sendKeys("C-u");
  await active.waitForPane((pane) => isEmptyComposerLine(liveComposerLine(pane)), TIMEOUT);
}

/** Presses Down, then types Z, which shows only once fx has handled Down, and returns the composer's text. */
async function composerAfterDown(active: TmuxSession): Promise<string> {
  await active.sendKeys("Down");
  await active.sendLiteralText("Z");
  return composerText(await active.waitForPane((pane) => liveComposerLine(pane).includes("Z"), TIMEOUT));
}

/** `chat` answers model requests; without it, a model request fails. */
function start(_prefix: string, options: UsageFakeOptions, chat?: (body: string) => Response | Promise<Response>) {
  const root = makeSkillFixtureRoot();
  const home = join(root, "home");
  mkdirSync(home);
  const clock = join(root, "clock");
  writeUsageClock(clock, USAGE_NOW_MS);
  const fake = usageFake(options);
  const gateway = chat
    ? startDynamicFakeGateway(chat, { usage: fake.handler })
    : startFakeGateway([], { usage: fake.handler });
  stop = () => {
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  };
  const env = {
    ...usageEnv(gateway.baseUrl, clock),
    HOME: realpathSync(home),
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_AUTO_UPGRADE: "0",
  };
  return { home, clock, fake, env };
}

describe.skipIf(!tmuxAvailable())("tui: /usage", () => {
  test(
    "an API key's /usage shows AI Gateway's spend by period and model",
    async () => {
      const { fake, env } = start("fx-tui-usage-key-", { report: (from) => rows(from) });
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      // The header says "updated" only once the report and the Token Pass
      // credits have both answered; the report's rows can show first.
      const month = await session.waitForPane(
        (pane) => pane.includes("usage  today  7d [month]") && pane.includes("API key (AI_GATEWAY_API_KEY) · updated"),
        TIMEOUT,
      );
      expect(month).toContain("  model");
      expect(month).toMatch(/today\s+\$0\.5000\s+2\s/);
      expect(month).toMatch(/month\s+\$2\.50\s+6\s/);
      expect(month.indexOf("provider/month")).toBeLessThan(month.indexOf("provider/today"));
      expect(month).not.toContain("provider/week");
      expect(month).toContain("tab period");
      expect(month).toContain("ctrl+r refresh");
      expect(month).toContain("esc close");
      expect(fake.reportRanges()).toEqual([
        `${TODAY}..${TODAY}`,
        "2026-10-06..2026-10-11",
        "2026-10-01..2026-10-11",
      ]);

      await session.sendKeys("Tab");
      const today = await session.waitForText("usage [today] 7d  month", TIMEOUT);
      expect(today).not.toContain("provider/month");
      await session.sendKeys("Tab");
      const week = await session.waitForText("usage  today [7d] month", TIMEOUT);
      expect(week).toContain("provider/week");
      expect(week).not.toContain("provider/month");

      // ctrl+r refreshes at once, inside the one-minute floor, and reads only today.
      await session.sendHexBytes(["12"]);
      await session.waitForPane(() => fake.reportRanges().length === 4, TIMEOUT);
      expect(fake.reportRanges()[3]).toBe(`${TODAY}..${TODAY}`);

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period"), TIMEOUT);
      // Reopening inside the floor shows the cache without reading again.
      await session.sendText("/usage");
      await session.waitForText("usage  today [7d] month", TIMEOUT);
      expect(fake.reportRanges()).toHaveLength(4);
      const pane = await session.capturePane();
      expect(pane).not.toContain("e2e-usage-key");
    },
    TIMEOUT * 2,
  );

  test(
    "Ctrl+O over /usage gives the frame back to the menu, and Esc then closes the menu",
    async () => {
      const { env } = start("fx-tui-usage-ctrl-o-", { report: (from) => rows(from) });
      const tracePath = join(env.HOME, "trace.log");
      const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "full_transcript" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);

      await session.sendKeys("C-o");
      // Ctrl+O opens the full transcript, and the next frame closes it again for the menu.
      const back = await session.waitForPane(
        (pane) =>
          trace().includes("depth_transition from=inline to=full") &&
          trace().includes("close_full_transcript") &&
          pane.includes("usage  today  7d [month]") &&
          !pane.includes("pgup/pgdn scroll"),
        TIMEOUT,
      );
      expect(back).toContain("tab period");

      // The transcript is gone, so Esc closes the menu itself.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period") && !pane.includes("pgup/pgdn scroll"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
    },
    TIMEOUT * 2,
  );

  test(
    "an fx login's /usage refused for a token another fx replaced reads again with the newer stored login",
    async () => {
      const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
      let usage: ReturnType<typeof usageFake> | undefined;
      const { home, fake, env } = start("fx-tui-usage-renewed-", {
        // The fake records each request before it answers.
        report: (from) => usage?.requests.at(-1)?.authorization === "Bearer launch-token"
          ? Response.json({ error: { message: "token expired" } }, { status: 401 })
          : rows(from),
      });
      usage = fake;
      const stopGateway = stop;
      stop = () => {
        stopGateway?.();
        issuer.stop();
      };
      writeFxLogin(home, issuer.issuerUrl, "launch-token");
      session = await TmuxSession.create({
        env: { ...env, FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl, FX_OAUTH_CLIENT_ID: "test-client", FX_NO_OPEN_BROWSER: "1" },
      });
      await session.waitForComposer(TIMEOUT);
      // Another fx renews the shared login after this one read it.
      rotateFxLogin(home, "rotated-token");
      await session.sendText("/usage");
      const month = await session.waitForText("usage  today  7d [month]", TIMEOUT);
      expect(month).toContain("(fx login) · updated");
      expect(month).toMatch(/month\s+\$2\.50\s+6\s/);
      expect(fake.requests.filter((request) => request.path === "/v1/report").map((request) => request.authorization)).toEqual([
        "Bearer launch-token",
        "Bearer rotated-token",
        "Bearer rotated-token",
        "Bearer rotated-token",
      ]);
      expect(issuer.refreshes).toHaveLength(0);
    },
    TIMEOUT * 2,
  );

  test(
    "an fx login whose team's plan cannot read usage reports says so, not that the sign-in was refused",
    async () => {
      const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
      // AI Gateway's answer to a Hobby or Pro trial team, whose sign-in still runs models.
      const { home, fake, env } = start("fx-tui-usage-plan-", {
        report: () => Response.json({ error: { message: "Custom reporting requires a paid plan" } }, { status: 403 }),
      });
      const stopGateway = stop;
      stop = () => {
        stopGateway?.();
        issuer.stop();
      };
      writeFxLogin(home, issuer.issuerUrl, "launch-token");
      session = await TmuxSession.create({
        env: { ...env, FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl, FX_OAUTH_CLIENT_ID: "test-client", FX_NO_OPEN_BROWSER: "1" },
      });
      await session.waitForComposer(TIMEOUT);
      // Another fx renews the shared login, so a retry would have a newer token to send.
      rotateFxLogin(home, "rotated-token");
      await session.sendText("/usage");
      const pane = await session.waitForText("usage reports aren't available for this team", TIMEOUT);
      expect(pane).toContain("(fx login)");
      expect(pane).not.toContain("refused this sign-in");
      // A newer token cannot change what the plan allows, so fx asks once.
      expect(fake.requests.filter((request) => request.path === "/v1/report").map((request) => request.authorization)).toEqual([
        "Bearer launch-token",
      ]);
      expect(issuer.refreshes).toHaveLength(0);
    },
    TIMEOUT * 2,
  );

  test(
    "Codex /usage shows the ChatGPT plan's limits, tokens, and model shares",
    async () => {
      const { home, fake, env } = start("fx-tui-usage-codex-", {
        codex: {
          usage: codexUsageBody(),
          profile: codexProfileBody(),
          breakdown: codexBreakdownBody(),
        },
      });
      writeChatGptLogin(home, "acct_e2e");
      session = await TmuxSession.create({ env: { ...env, FX_PROVIDER: "codex", FX_MODEL: "gpt-5.6-sol" } });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const pane = await session.waitForText("gpt-e2e-large", TIMEOUT);
      expect(pane).toContain("usage  today  7d [month]");
      expect(pane).toContain("codex (ChatGPT), samdoe · updated");
      expect(pane).toContain("42%");
      expect(pane).toContain("pro");
      expect(pane).toContain("12.40");
      expect(fake.requests.length).toBeGreaterThanOrEqual(3);
      for (const request of fake.requests) {
        expect(request.chatgptAccount).toBe("acct_e2e");
      }
      expect(fake.reportRanges()).toEqual([]);
    },
    TIMEOUT,
  );

  test(
    "Grok /usage shows the plan's weekly allowance, credits, and pay as you go",
    async () => {
      const { home, fake, env } = start("fx-tui-usage-grok-", {
        grok: { billing: grokBillingBody(), settings: grokSettingsBody() },
      });
      writeGrokLogin(home, "acct_grok_e2e");
      session = await TmuxSession.create({ env: { ...env, FX_PROVIDER: "grok", FX_MODEL: "grok-4.20" } });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const pane = await session.waitForText("SuperGrok Heavy", TIMEOUT);
      expect(menuShown(pane, "usage")).toBe(true);
      expect(pane).toContain("grok (xAI) · updated");
      expect(pane).toMatch(/63%\s+in 2d 5h/);
      expect(pane).toContain("$12.50");
      expect(pane).toContain("$3.00 of $100.00");
      expect(pane).toContain("ctrl+r refresh");
      expect(pane).not.toContain("tab period");
      expect(fake.requests.map((request) => request.path).sort()).toEqual(["/billing", "/settings"]);
      for (const request of fake.requests) {
        expect(request.grokUser).toBe("acct_grok_e2e");
      }
    },
    TIMEOUT,
  );

  test(
    "Google /usage shows monthly allowance and model shares at 120x40 and narrow width, and key mode stays unavailable without Gateway copy",
    async () => {
      const { home, fake, env } = start("fx-tui-usage-google-", {
        google: { usage: googleUsageBody() },
      });
      writeGoogleLogin(home, "acct_google_e2e", "ya29.google-tui");
      session = await TmuxSession.create({
        width: 120,
        height: 40,
        env: { ...env, FX_PROVIDER: "google", FX_MODEL: "gemini-4-hydrogen" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const pane120 = await session.waitForText("5.1% used, 94.9% left this month", TIMEOUT);
      expect(pane120).toContain("usage: Google AI Ultra plan");
      expect(pane120).toContain("resets in 19d 16h");
      expect(pane120).toContain("Share of usage by model");
      expect(pane120).toContain("gemini-4-neon");
      expect(pane120).toContain("70%");
      expect(pane120).toContain("gemini-4-hydrogen");
      expect(pane120).toContain("30%");
      expect(pane120).toContain("ctrl+r refresh");
      expect(pane120).toContain("esc close");
      expect(pane120).not.toContain("tab period");
      expect(pane120).not.toContain("AI Gateway");
      expect(fake.requests).toHaveLength(1);
      expect(fake.requests[0]).toMatchObject({
        path: "/v1alpha:getUsagePerUserQuota",
        authorization: "Bearer ya29.google-tui",
        team: null,
        dpop: null,
        apiKey: null,
      });

      // Narrow terminal keeps the balance and model shares readable.
      await session.resizeWindow(50, 30, 400);
      const pane50 = await session.waitForPane(
        (pane) => pane.includes("5.1% used, 94.9% left this month") && pane.includes("gemini-4-neon") && pane.includes("70%"),
        TIMEOUT,
      );
      expect(pane50).toContain("Share of usage by model");
      expect(pane50).toContain("30%");

      // ctrl+r refreshes at once inside the one-minute floor.
      await session.sendHexBytes(["12"]);
      await session.waitForPane(() => fake.requests.length === 2, TIMEOUT);
      await session.kill();
      session = null;

      // Key mode shows unavailable without calling Google or Gateway and never mentions AI Gateway.
      const keyFixture = start("fx-tui-usage-google-key-", {
        google: { usage: googleUsageBody() },
      });
      session = await TmuxSession.create({
        width: 120,
        height: 40,
        env: { ...keyFixture.env, FX_PROVIDER: "google", FX_MODEL: "gemini-4-hydrogen", GEMINI_API_KEY: "test-gemini-key" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const keyPane = await session.waitForText("Gemini API key has no plan allowance", TIMEOUT);
      expect(keyPane).toContain("/provider google plan");
      expect(keyPane).not.toContain("AI Gateway");
      expect(keyPane).toContain("esc close");
      expect(keyFixture.fake.requests).toHaveLength(0);
    },
    TIMEOUT * 2,
  );

  test(
    "/usage shows today's numbers while the 7-day range is still pending",
    async () => {
      let mark7dStarted!: () => void;
      const weekStarted = new Promise<void>((resolve) => {
        mark7dStarted = resolve;
      });
      let release7d!: () => void;
      const weekGate = new Promise<void>((resolve) => {
        release7d = resolve;
      });
      const { env } = start("fx-tui-usage-progressive-", {
        report: async (from) => {
          if (from === "2026-10-06") {
            mark7dStarted();
            await weekGate;
          }
          return rows(from);
        },
      });
      try {
        session = await TmuxSession.create({
          env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/usage");
        await weekStarted;
        const partial = await session.waitForText("fetching month usage…", 5_000);
        expect(partial).toContain("updating…");
        expect(partial).toMatch(/today\s+\$0\.5000\s+2\s/);
        expect(partial).toMatch(/7d\s+-\s+-\s+-/);
        expect(partial).toMatch(/month\s+-\s+-\s+-/);
        expect(partial).not.toContain("fetching usage from AI Gateway");
        expect(partial).not.toContain("provider/month");

        await session.sendKeys("Tab");
        const todayTab = await session.waitForText("provider/today", 5_000);
        expect(todayTab).toContain("[today]");

        await session.sendKeys("Tab");
        const weekTab = await session.waitForText("fetching 7d usage…", 5_000);
        expect(weekTab).toContain("[7d]");

        await session.sendKeys("Tab");
        await session.waitForText("[month]", 5_000);

        release7d();
        const ready = await session.waitForText("provider/month", TIMEOUT);
        expect(ready).toContain("updated just now");
        expect(ready).toMatch(/month\s+\$2\.50\s+6\s/);
      } finally {
        release7d();
      }
    },
    TIMEOUT,
  );

  test(
    "/usage shows catalog header, composer search, ctrl+r refresh, and Esc order at 80 and 50 columns",
    async () => {
      const monthModels: ReportRow[] = [
        { model: "anthropic/claude-opus-4-6", request_count: 18, input_tokens: 120_000, output_tokens: 24_000, total_cost: 4.82 },
        { model: "openai/gpt-5", request_count: 14, input_tokens: 95_000, output_tokens: 18_000, total_cost: 2.65 },
        { model: "anthropic/claude-sonnet-4-5", request_count: 22, input_tokens: 180_000, output_tokens: 32_000, total_cost: 1.94 },
        { model: "openai/gpt-5-pro", request_count: 4, input_tokens: 28_000, output_tokens: 6_200, total_cost: 1.48 },
        { model: "google/gemini-2.5-pro", request_count: 9, input_tokens: 64_000, output_tokens: 11_000, total_cost: 0.72 },
        { model: "xai/grok-4", request_count: 6, input_tokens: 41_000, output_tokens: 7_500, total_cost: 0.54 },
        { model: "deepseek/deepseek-r1", request_count: 8, input_tokens: 55_000, output_tokens: 14_000, total_cost: 0.31 },
        { model: "meta/llama-4-maverick", request_count: 5, input_tokens: 30_000, output_tokens: 4_800, total_cost: 0.19 },
        { model: "mistral/mistral-large", request_count: 3, input_tokens: 19_000, output_tokens: 3_100, total_cost: 0.14 },
        { model: "cohere/command-a", request_count: 2, input_tokens: 12_000, output_tokens: 2_000, total_cost: 0.09 },
        { model: "qwen/qwen3-coder", request_count: 4, input_tokens: 24_000, output_tokens: 5_400, total_cost: 0.07 },
        { model: "perplexity/sonar-pro", request_count: 2, input_tokens: 8_000, output_tokens: 1_200, total_cost: 0.05 },
        { model: "moonshot/kimi-k2", request_count: 1, input_tokens: 6_000, output_tokens: 900, total_cost: 0.03 },
        { model: "minimax/minimax-m1", request_count: 1, input_tokens: 4_000, output_tokens: 600, total_cost: 0.02 },
      ];
      const todayModels: ReportRow[] = [
        { model: "anthropic/claude-opus-4-6", request_count: 3, input_tokens: 20_000, output_tokens: 4_000, total_cost: 0.80 },
        { model: "openai/gpt-5", request_count: 2, input_tokens: 12_000, output_tokens: 2_200, total_cost: 0.35 },
      ];
      const weekModels: ReportRow[] = [
        { model: "anthropic/claude-opus-4-6", request_count: 10, input_tokens: 70_000, output_tokens: 14_000, total_cost: 2.80 },
        { model: "openai/gpt-5", request_count: 8, input_tokens: 50_000, output_tokens: 9_000, total_cost: 1.40 },
        { model: "openai/gpt-5-pro", request_count: 2, input_tokens: 14_000, output_tokens: 3_000, total_cost: 0.70 },
      ];
      const { fake, env } = start("fx-tui-usage-search-", {
        report: (from) => from === TODAY ? todayModels : from === "2026-10-01" ? monthModels : weekModels,
      });
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key", FX_THEME: "dark" },
        width: 80,
        height: 34,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const pane80 = await session.waitForText("usage  today  7d [month]", TIMEOUT);
      expect(pane80).toContain("usage  today  7d [month]         API key (AI_GATEWAY_API_KEY) · updated just now");
      expect(pane80).toContain("4 more");
      expect(pane80).toContain("↑↓ navigate     tab period     enter detail     ctrl+r refresh     esc close");
      expect(pane80).not.toContain("❯");

      await session.sendHexBytes(["6f", "70"]);
      const filtered80 = await session.waitForPane((pane) => pane.includes("┃ op") && !pane.includes("4 more"), TIMEOUT);
      expect(filtered80).toContain("┃ op");
      expect(filtered80).toContain("anthropic/claude-opus-4-6");
      expect(filtered80).toContain("openai/gpt-5");
      expect(filtered80).toContain("anthropic/claude-sonnet-4-5");
      expect(filtered80).toContain("openai/gpt-5-pro");
      expect(filtered80).not.toContain("4 more");

      await session.resizeWindow(50, 34, 400);
      const filtered50 = await session.waitForText("↑↓ move  tab period  enter detail  ctrl+r  esc", TIMEOUT);
      expect(filtered50).toContain("usage  today  7d [month]");
      expect(filtered50).toContain("┃ op");

      await session.sendKeys("Down");
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      const detail = await session.waitForText("model 3 of 4", TIMEOUT);
      expect(detail).toContain("perf");

      const beforeReload = fake.reportRanges().length;
      await session.sendHexBytes(["12"]);
      await session.waitForPane(() => fake.reportRanges().length > beforeReload, TIMEOUT);

      // Esc 1: leave the detail for the table, which keeps the query.
      await session.sendKeys("Escape");
      const back = await session.waitForPane(
        (pane) => pane.includes("usage  today  7d [month]") && !pane.includes("model 3 of 4"),
        TIMEOUT,
      );
      expect(back).toContain("┃ op");
      // Esc 2: close /usage and clear the query.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("usage  today") && !pane.includes("┃ op"), TIMEOUT);
    },
    TIMEOUT * 2,
  );

  test(
    "/usage shows today and 7d when month fails, and month never shows today's spend",
    async () => {
      let markMonthStarted!: () => void;
      const monthStarted = new Promise<void>((resolve) => {
        markMonthStarted = resolve;
      });
      let releaseMonth!: () => void;
      const monthGate = new Promise<void>((resolve) => {
        releaseMonth = resolve;
      });
      const { env } = start("fx-tui-usage-month-fail-", {
        report: async (from) => {
          if (from === "2026-10-01") {
            markMonthStarted();
            await monthGate;
            return new Response("gateway error", { status: 500 });
          }
          return rows(from);
        },
      });
      try {
        session = await TmuxSession.create({
          env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/usage");
        await monthStarted;
        const loading = await session.waitForText("fetching month usage…", 5_000);
        expect(loading).toContain("updating…");
        expect(loading).toMatch(/today\s+\$0\.5000\s+2\s/);
        expect(loading).toMatch(/7d\s+\$0\.7500\s+3\s/);
        expect(loading).toMatch(/month\s+-\s+-\s+-/);
        expect(loading).not.toContain("provider/today");

        releaseMonth();
        const failed = await session.waitForText("month usage unavailable", TIMEOUT);
        expect(failed).toContain("AI Gateway error, last updated just now");
        expect(failed).toMatch(/today\s+\$0\.5000\s+2\s/);
        expect(failed).toMatch(/7d\s+\$0\.7500\s+3\s/);
        expect(failed).toMatch(/month\s+-\s+-\s+-/);
        expect(failed).not.toMatch(/month\s+\$0\.5000/);
      } finally {
        releaseMonth();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "personal shortcut opening /usage preserves an existing composer draft across Esc",
    async () => {
      const { home, env } = start("fx-tui-usage-shortcut-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      const draft = "please fix the login bug";
      await session.sendLiteralText(draft);
      await session.waitForText(draft, TIMEOUT);

      // Ctrl+F (0x06) opens /usage with an empty search box instead of filtering on the draft.
      await session.sendHexBytes(["06"]);
      const opened = await session.waitForText("tab period", TIMEOUT);
      expect(opened).toContain("usage  today  7d [month]");
      expect(opened).not.toContain(draft);
      expect(opened).not.toContain("No matching models");

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period") && pane.includes(draft), TIMEOUT);

      // Typed /usage with an empty composer still closes cleanly to an empty composer.
      await session.sendKeys("C-u");
      await session.waitForPane((pane) => !pane.includes(draft), TIMEOUT);
      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period") && !pane.includes(draft), TIMEOUT);
    },
    TIMEOUT,
  );

  test(
    "personal shortcut opening /usage keeps a draft history browsing set aside behind the empty composer across Esc",
    async () => {
      const { home, env } = start("fx-tui-usage-browsed-esc-", { report: (from) => rows(from) }, () =>
        fakeGatewayFinalText("prior reply done"),
      );
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("prior prompt");
      await session.waitForText("prior reply done", TIMEOUT);
      await session.waitForPane((pane) => isEmptyComposerLine(liveComposerLine(pane)), TIMEOUT);

      await browseAwayFromDraft(session, "keep my browsed draft", "prior prompt");
      await session.sendHexBytes(["06"]);
      await session.waitForText("tab period", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period"), TIMEOUT);

      expect(await composerAfterDown(session)).toBe("keep my browsed draftZ");
    },
    TIMEOUT * 2,
  );

  test(
    "a given-back prompt while a shortcut's /usage is open follows a draft history browsing set aside behind the empty composer",
    async () => {
      let releaseFail!: () => void;
      const failGate = new Promise<void>((r) => {
        releaseFail = r;
      });
      let requestSeen!: () => void;
      const seenGate = new Promise<void>((r) => {
        requestSeen = r;
      });
      const { home, env } = start("fx-tui-usage-browsed-fail-", { report: (from) => rows(from) }, async () => {
        requestSeen();
        await failGate;
        const body =
          'data: {"type":"error","error":{"code":"invalid_request_error","message":"bad input"}}\n\n' +
          'data: {"type":"finish","finishReason":{"unified":"error","raw":"provider_error"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n' +
          "data: [DONE]\n\n";
        return new Response(body, { status: 200, headers: { "Content-Type": "text/event-stream" } });
      });
      const stopGateway = stop;
      stop = () => {
        releaseFail();
        stopGateway?.();
      };
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("failing prompt");
      await seenGate;

      await browseAwayFromDraft(session, "keep my browsed draft", "failing prompt");
      await session.sendHexBytes(["06"]);
      await session.waitForText("tab period", TIMEOUT);

      // The failed prompt closes /usage, browsing gives the draft back as
      // Down would, and the prompt follows it.
      releaseFail();
      const back = await session.waitForPane(
        (pane) => !pane.includes("tab period") && liveComposerLine(pane).includes("failing prompt"),
        TIMEOUT,
      );
      const composerRows = back.split("\n").filter(isComposerLine);
      expect(composerRows.findLastIndex((row) => row.includes("keep my browsed draft"))).toBeLessThan(
        composerRows.findLastIndex((row) => row.includes("failing prompt")),
      );
      expect(await composerAfterDown(session)).toBe("failing promptZ");
    },
    TIMEOUT * 2,
  );

  test(
    "one Esc closes /usage with a typed query and gives back the draft it set aside",
    async () => {
      const { home, env } = start("fx-tui-usage-one-esc-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      const draft = "please fix the login bug";
      await session.sendLiteralText(draft);
      await session.waitForText(draft, TIMEOUT);
      await session.sendHexBytes(["06"]);
      await session.waitForText("tab period", TIMEOUT);
      await session.sendLiteralText("prov");
      await session.waitForText("┃ prov", TIMEOUT);

      await session.sendKeys("Escape");
      const closed = await session.waitForPane((pane) => !pane.includes("tab period"), 5_000);
      const composer = closed.split("\n").find((line) => line.includes("┃")) ?? "";
      expect(composer).toContain(draft);
      expect(composer).not.toContain("prov");
    },
    TIMEOUT,
  );

  test(
    "E1: Right arrow on /provider codex under /usage keeps /usage open and leaves query unchanged",
    async () => {
      const { env } = start("fx-tui-usage-right-", { report: (from) => rows(from) });
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      await session.sendLiteralText("/provider codex");
      await session.waitForText("┃ /provider codex", TIMEOUT);
      await session.sendKeys("Right");
      await session.sendKeys("Tab");
      const pane = await session.waitForText("usage [today] 7d  month", 5_000);
      const composer = pane.split("\n").find((line) => line.includes("┃")) ?? "";
      expect(composer).toContain("/provider codex");
    },
    TIMEOUT,
  );

  test(
    "E2: switching away from /usage via Ctrl+X clears search query instead of leaving it in composer",
    async () => {
      const { env } = start("fx-tui-usage-agents-", { report: (from) => rows(from) });
      session = await TmuxSession.create({
        cmd: `"${FX_BIN}" --instances 2`,
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      await session.sendLiteralText("op");
      await session.waitForText("┃ op", TIMEOUT);
      await session.sendHexBytes(["18"]);
      await session.waitForPane((pane) => menuShown(pane, "agents", 2), 5_000);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !menuShown(pane, "agents", 2), 5_000);
      await session.sendLiteralText("x");
      const pane = await session.waitForText("┃", 5_000);
      const composer = pane.split("\n").find((line) => line.includes("┃")) ?? "";
      expect(composer).toContain("x");
      expect(composer).not.toContain("op");
    },
    TIMEOUT,
  );

  test(
    "E3: bracketed-pasting a PNG path under /usage keeps path as search text and attaches no image",
    async () => {
      const { home, env } = start("fx-tui-usage-png-", { report: (from) => rows(from) });
      const pngPath = join(home, "tiny.png");
      writeFileSync(
        pngPath,
        Buffer.from(
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
          "base64",
        ),
      );
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      const pasteBytes = Buffer.from(`\x1b[200~${pngPath}\x1b[201~`, "utf8");
      await session.sendHexBytes(Array.from(pasteBytes, (b) => b.toString(16).padStart(2, "0")));
      const during = await session.waitForText("tiny.png", 5_000);
      expect(during).not.toContain("[Image 1]");

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tiny.png") && !pane.includes("tab period"), 5_000);
      await session.sendLiteralText("after");
      const after = await session.waitForText("┃ after", 5_000);
      expect(after).not.toContain("[Image 1]");
    },
    TIMEOUT,
  );

  test(
    "E4: bracketed-pasting $demo under /usage does not hijack Tab via skills menu",
    async () => {
      const { home, env } = start("fx-tui-usage-skill-", { report: (from) => rows(from) });
      const skillDir = join(home, ".fx", "skills", "demo");
      mkdirSync(skillDir, { recursive: true });
      writeFileSync(join(skillDir, "SKILL.md"), "---\nname: demo\ndescription: demo skill\n---\nDemo\n");
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      const pasteBytes = Buffer.from("\x1b[200~$demo\x1b[201~", "utf8");
      await session.sendHexBytes(Array.from(pasteBytes, (b) => b.toString(16).padStart(2, "0")));
      await session.waitForText("┃ $demo", 5_000);
      await session.sendKeys("Tab");
      const switched = await session.waitForText("usage [today] 7d  month", 5_000);
      expect(switched).toContain("[today]");
    },
    TIMEOUT,
  );

  test(
    "E5: Ctrl+C under /usage preserves stashed draft text and attached image without tracing draft cleared",
    async () => {
      const { home, env } = start("fx-tui-usage-img-ctrlc-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      const pngPath = join(home, "tiny.png");
      writeFileSync(
        pngPath,
        Buffer.from(
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
          "base64",
        ),
      );
      const tracePath = join(home, "trace.log");
      session = await TmuxSession.create({
        env: {
          ...env,
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input",
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendLiteralText("keep draft ");
      await session.waitForText("┃ keep draft", TIMEOUT);
      const pasteBytes = Buffer.from(`\x1b[200~${pngPath}\x1b[201~`, "utf8");
      await session.sendHexBytes(Array.from(pasteBytes, (b) => b.toString(16).padStart(2, "0")));
      await session.waitForText("[Image 1]", TIMEOUT);

      await session.sendHexBytes(["06"]);
      await session.waitForText("tab period", TIMEOUT);
      await session.sendLiteralText("gp");
      await session.waitForText("┃ gp", TIMEOUT);
      await session.sendHexBytes(["03"]);
      await session.waitForPane((pane) => !pane.includes("┃ gp"), 5_000);
      await session.sendKeys("Escape");
      const restored = await session.waitForPane(
        (pane) => !pane.includes("tab period") && pane.includes("keep draft"),
        5_000,
      );
      expect(restored).toContain("[Image 1]");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain("draft cleared reason=ctrl_c");
    },
    TIMEOUT,
  );

  test(
    "Ctrl+C on an empty /usage closes it and gives the draft back without arming exit",
    async () => {
      const { home, env } = start("fx-tui-usage-ctrlc-close-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      const tracePath = join(home, "trace.log");
      session = await TmuxSession.create({
        env: {
          ...env,
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input",
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendLiteralText("keep draft");
      await session.waitForText("┃ keep draft", TIMEOUT);
      await session.sendHexBytes(["06"]);
      await session.waitForText("usage  today  7d [month]", TIMEOUT);

      // The exit hint used to replace only the hint row while /usage stayed
      // open, so the menu looked closed and came back when the hint timed out.
      await session.sendHexBytes(["03"]);
      const closed = await session.waitForPane(
        (pane) => !pane.includes("usage  today") && pane.includes("┃ keep draft"),
        5_000,
      );
      expect(closed).not.toContain("press ctrl+c again to exit");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("usage menu closed and its query cleared reason=ctrl_c ");
      expect(trace).not.toContain("ctrl_c_exit_hint_armed");

      // Typing goes to the draft, not to a /usage search.
      await session.sendLiteralText("!");
      const typed = await session.waitForText("┃ keep draft!", 5_000);
      expect(typed).not.toContain("usage  today");
    },
    TIMEOUT,
  );

  test(
    "Ctrl+C that closes /usage disarms an exit armed before a shortcut opened it",
    async () => {
      const { home, env } = start("fx-tui-usage-ctrlc-armed-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      const tracePath = join(home, "trace.log");
      session = await TmuxSession.create({
        env: {
          ...env,
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input",
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendHexBytes(["03"]);
      await session.waitForText("press ctrl+c again to exit", 5_000);
      await session.sendHexBytes(["06"]);
      await session.waitForText("usage  today  7d [month]", TIMEOUT);

      await session.sendHexBytes(["03"]);
      const closed = await session.waitForPane(
        (pane) => !pane.includes("usage  today") && !pane.includes("press ctrl+c again to exit"),
        5_000,
      );
      expect(closed).toContain("┃");
      const trace = readFileSync(tracePath, "utf8");
      // The shortcut's key ends the armed exit before /usage opens.
      expect(trace).toContain("event=ctrl_c_exit_disarmed reason=bound_chord");
      expect(trace).toContain("usage menu closed and its query cleared reason=ctrl_c ");
    },
    TIMEOUT,
  );

  test(
    "a personal shortcut that opens /help ends an armed Ctrl+C exit, so Ctrl+C then closes /help and fx stays",
    async () => {
      const { home, env } = start("fx-tui-usage-chord-armed-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/help" } }),
      );
      const tracePath = join(home, "trace.log");
      session = await TmuxSession.create({
        env: {
          ...env,
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input",
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendHexBytes(["03"]);
      await session.waitForText("press ctrl+c again to exit", 5_000);
      await session.sendHexBytes(["06"]);
      // The shortcut's key ends the armed exit, so /help shows its own hint.
      await session.waitForPane(
        (pane) => helpMenuShown(pane) && !pane.includes("press ctrl+c again to exit"),
        5_000,
      );

      await session.sendHexBytes(["03"]);
      await session.waitForPane(
        (pane) => !helpMenuShown(pane) && !pane.includes("press ctrl+c again to exit"),
        5_000,
      );
      expect(session.isAlive()).toBe(true);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=ctrl_c_exit_disarmed reason=bound_chord");
    },
    TIMEOUT,
  );

  test(
    "B1828 E1: Ctrl+C keeps /usage selection when opening detail with Enter",
    async () => {
      const { env } = start("fx-tui-usage-ctrlc-sel-", {
        report: () => [
          { model: "anthropic/claude-opus-4-6", request_count: 4, input_tokens: 40, output_tokens: 8, total_cost: 2 },
          { model: "openai/gpt-5", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 },
        ],
      });
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      const otherModel = "anthropic/claude-opus-4-6";
      await session.waitForText(otherModel, TIMEOUT);
      await session.sendLiteralText("gpt");
      await session.waitForPane((pane) => pane.includes("┃ gpt") && !pane.includes(otherModel), TIMEOUT);
      await session.sendHexBytes(["03"]);
      await session.waitForText(otherModel, TIMEOUT);
      await session.sendKeys("Enter");
      const detail = await session.waitForText("usage: openai/gpt-5", 5_000);
      expect(detail).toContain("model 2 of 2");
    },
    TIMEOUT,
  );

  test(
    "Ctrl+N with no newer prompt to show keeps the /usage detail screen and its model",
    async () => {
      const { env } = start("fx-tui-usage-ctrl-n-", {
        report: () => [
          { model: "anthropic/claude-opus-4-6", request_count: 4, input_tokens: 40, output_tokens: 8, total_cost: 2 },
          { model: "openai/gpt-5", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 },
        ],
      });
      session = await TmuxSession.create({
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("model 2 of 2", 5_000);

      // Ctrl+N changes no text, so the menu keeps its view. Up then shows
      // the first model's details, which a reset table would not.
      await session.sendHexBytes(["0e"]);
      await session.sendKeys("Up");
      const previous = await session.waitForText("model 1 of 2", 5_000);
      expect(previous).toContain("usage: anthropic/claude-opus-4-6");
    },
    TIMEOUT,
  );

  test(
    "B1828 E2: failed turn while /usage is open closes /usage and restores prompt",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-restore-"));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));
      const clock = join(root, "clock");
      writeUsageClock(clock, USAGE_NOW_MS);
      const fake = usageFake({ report: (from) => rows(from) });

      let releaseFail!: () => void;
      const failGate = new Promise<void>((r) => {
        releaseFail = r;
      });
      let requestSeen!: () => void;
      const seenGate = new Promise<void>((r) => {
        requestSeen = r;
      });

      const gateway = startDynamicFakeGateway(
        async () => {
          requestSeen();
          await failGate;
          const body =
            'data: {"type":"error","error":{"code":"invalid_request_error","message":"bad input"}}\n\n' +
            'data: {"type":"finish","finishReason":{"unified":"error","raw":"provider_error"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n' +
            "data: [DONE]\n\n";
          return new Response(body, { status: 200, headers: { "Content-Type": "text/event-stream" } });
        },
        { usage: fake.handler },
      );
      stop = () => {
        releaseFail();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const env = {
        ...usageEnv(gateway.baseUrl, clock),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
      };

      session = await TmuxSession.create({ env });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("restore my failed prompt");
      await seenGate;

      await session.sendText("/usage");
      await session.waitForText("usage  today  7d [month]", TIMEOUT);

      releaseFail();
      const restored = await session.waitForPane((pane) => {
        if (pane.includes("tab period")) return false;
        const barCount = pane.split("\n").filter((line) => line.startsWith("┃")).length;
        return barCount >= 2 && lastComposerLine(pane) === "┃ restore my failed prompt";
      }, 5_000);
      expect(lastComposerLine(restored)).toBe("┃ restore my failed prompt");
    },
    TIMEOUT,
  );

  test(
    "1874_E1: /usage keeps cached 7d and month from an earlier UTC day when today arrives and 7d/month fail",
    async () => {
      const DAY_MS = 24 * 60 * 60 * 1000;
      const YESTERDAY_MS = USAGE_NOW_MS - DAY_MS;
      const YESTERDAY = utcDate(YESTERDAY_MS);
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-keep-cached-"));
      const home = join(root, "home");
      mkdirSync(home);
      const clock = join(root, "clock");
      writeUsageClock(clock, YESTERDAY_MS);

      let failDay2 = false;
      const fake = usageFake({
        report: (from) => {
          if (!failDay2) {
            if (from === YESTERDAY) {
              return [{ model: "provider/yday", request_count: 1, input_tokens: 10, output_tokens: 5, total_cost: 1.0 }];
            }
            if (from === "2026-10-05") {
              return [{ model: "provider/week-cached", request_count: 5, input_tokens: 50, output_tokens: 20, total_cost: 10.0 }];
            }
            if (from === "2026-10-01") {
              return [{ model: "provider/month-cached", request_count: 15, input_tokens: 150, output_tokens: 60, total_cost: 30.0 }];
            }
          } else {
            if (from === TODAY) {
              return [{ model: "provider/today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
            }
            return new Response("gateway error", { status: 500 });
          }
          return [];
        },
      });
      const gateway = startFakeGateway([], { usage: fake.handler });
      stop = () => {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const env = {
        ...usageEnv(gateway.baseUrl, clock),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
      };

      const seedProc = bunSpawnFx(["usage", "--period", "month"], {
        env: fxChildEnv({
          ...usageEnv(gateway.baseUrl, clock),
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_SOUND: "0",
        }),
        stdout: "pipe",
        stderr: "pipe",
      });
      const [seedOut, seedCode] = await Promise.all([new Response(seedProc.stdout).text(), seedProc.exited]);
      expect(seedCode).toBe(0);
      expect(seedOut).toContain("provider/month-cached");

      writeUsageClock(clock, USAGE_NOW_MS);
      failDay2 = true;

      session = await TmuxSession.create({ env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const pane = await session.waitForText("AI Gateway error", TIMEOUT);
      expect(pane).toMatch(/today\s+\$0\.5000\s+2\s/);
      expect(pane).toMatch(/7d\s+\$10\.00\s+5\s/);
      expect(pane).toMatch(/month\s+\$30\.00\s+15\s/);
      expect(pane).toContain("provider/month-cached");
      expect(pane).not.toContain("month usage unavailable");
    },
    TIMEOUT * 2,
  );

  test(
    "2026_E1: /usage keeps uncached in-memory 7d across midnight and when a fetch straddles midnight",
    async () => {
      const DAY_MS = 24 * 60 * 60 * 1000;
      const DAY1_MS = USAGE_NOW_MS - DAY_MS;
      const DAY1 = utcDate(DAY1_MS);
      const DAY2 = TODAY;
      const DAY3_MS = USAGE_NOW_MS + DAY_MS;
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-midnight-straddle-"));
      const home = join(root, "home");
      mkdirSync(home);
      const clock = join(root, "clock");
      writeUsageClock(clock, DAY1_MS);

      let phase: "day1" | "day2" | "straddle" = "day1";
      let monthCalls = 0;
      let releaseDay2Week!: () => void;
      const day2WeekGate = new Promise<void>((r) => {
        releaseDay2Week = r;
      });
      let day2WeekSeen!: () => void;
      const day2WeekSeenGate = new Promise<void>((r) => {
        day2WeekSeen = r;
      });
      let releaseStraddleWeek!: () => void;
      const straddleWeekGate = new Promise<void>((r) => {
        releaseStraddleWeek = r;
      });
      let straddleWeekSeen!: () => void;
      const straddleWeekSeenGate = new Promise<void>((r) => {
        straddleWeekSeen = r;
      });

      const fake = usageFake({
        report: async (from) => {
          if (phase === "day1") {
            if (from === DAY1) {
              return [{ model: "provider/day1-today", request_count: 1, input_tokens: 10, output_tokens: 5, total_cost: 1.0 }];
            }
            if (from === "2026-10-05") {
              return [{ model: "provider/week-d1", request_count: 4, input_tokens: 40, output_tokens: 10, total_cost: 10.0 }];
            }
            if (from === "2026-10-01") monthCalls += 1;
            return new Response("gateway error", { status: 500 });
          }
          if (phase === "day2") {
            if (from === DAY2) {
              return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
            }
            if (from === "2026-10-06") {
              day2WeekSeen();
              await day2WeekGate;
              return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
            }
            if (from === "2026-10-01") monthCalls += 1;
            return new Response("gateway error", { status: 500 });
          }
          if (from === DAY2) {
            return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
          }
          if (from === "2026-10-06") {
            straddleWeekSeen();
            await straddleWeekGate;
            return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
          }
          if (from === "2026-10-01") monthCalls += 1;
          return new Response("gateway error", { status: 500 });
        },
      });
      const gateway = startFakeGateway([], { usage: fake.handler });
      stop = () => {
        releaseDay2Week();
        releaseStraddleWeek();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const env = {
        ...usageEnv(gateway.baseUrl, clock),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
      };

      session = await TmuxSession.create({ env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");

      // Day 1: uncached in-memory 7d arrives while month fails; switch to [7d] tab so model rows show.
      await session.waitForPane(
        (pane) => monthCalls >= 1 && pane.includes("AI Gateway error") && /7d\s+\$11\.00/.test(pane),
        TIMEOUT,
      );
      await session.sendKeys("Tab");
      await session.waitForText("[today]", TIMEOUT);
      await session.sendKeys("Tab");
      const day1Pane = await session.waitForText("provider/week-d1", TIMEOUT);
      expect(day1Pane).toContain("[7d]");

      // Advance past UTC midnight to Day 2: uncached Day 1 7d stays visible while Day 2 7d waits.
      phase = "day2";
      writeUsageClock(clock, USAGE_NOW_MS);
      await session.sendHexBytes(["12"]);
      await day2WeekSeenGate;
      const day2Waiting = await session.waitForPane(
        (pane) => /today\s+\$0\.5000/.test(pane),
        TIMEOUT,
      );
      expect(day2Waiting).toContain("provider/week-d1");
      expect(day2Waiting).toMatch(/7d\s+\$10\.00/);

      // Release Day 2 7d (month still fails so cache stays uncached in memory).
      releaseDay2Week();
      const day2Ready = await session.waitForPane(
        (pane) => monthCalls >= 2 && pane.includes("provider/week-d2") && pane.includes("AI Gateway error") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(day2Ready).toMatch(/7d\s+\$23\.00/);

      // Start a Day 2 fetch, advance past UTC midnight to Day 3 while 7d is in flight, then release 7d.
      phase = "straddle";
      await session.sendHexBytes(["12"]);
      await straddleWeekSeenGate;
      writeUsageClock(clock, DAY3_MS);
      releaseStraddleWeek();

      const afterStraddle = await session.waitForPane(
        (pane) => monthCalls >= 3 && pane.includes("AI Gateway error") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(afterStraddle).toContain("provider/week-d2");
      expect(afterStraddle).toMatch(/7d\s+\$22\.50/);
      expect(afterStraddle).not.toContain("press ctrl+r to retry");
    },
    TIMEOUT * 2,
  );

  test(
    "2065_E1: /usage keeps Day 1 7d when clock steps back from Day 2 to Day 1 mid-fetch and recovers forward",
    async () => {
      const DAY_MS = 24 * 60 * 60 * 1000;
      const DAY1_MS = USAGE_NOW_MS - DAY_MS;
      const DAY1 = utcDate(DAY1_MS);
      const DAY2 = TODAY;
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-backjump-"));
      const home = join(root, "home");
      mkdirSync(home);
      const clock = join(root, "clock");
      writeUsageClock(clock, DAY1_MS);

      let phase: "day1" | "day2-back" | "day2-forward" = "day1";
      let monthCalls = 0;
      let releaseDay2Week!: () => void;
      const day2WeekGate = new Promise<void>((r) => {
        releaseDay2Week = r;
      });
      let day2WeekSeen!: () => void;
      const day2WeekSeenGate = new Promise<void>((r) => {
        day2WeekSeen = r;
      });

      const fake = usageFake({
        report: async (from) => {
          if (phase === "day1") {
            if (from === DAY1) {
              return [{ model: "provider/day1-today", request_count: 1, input_tokens: 10, output_tokens: 5, total_cost: 1.0 }];
            }
            if (from === "2026-10-05") {
              return [{ model: "provider/week-d1", request_count: 4, input_tokens: 40, output_tokens: 10, total_cost: 10.0 }];
            }
            if (from === "2026-10-01") monthCalls += 1;
            return new Response("gateway error", { status: 500 });
          }
          if (phase === "day2-back") {
            if (from === DAY2) {
              return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
            }
            if (from === "2026-10-06") {
              day2WeekSeen();
              await day2WeekGate;
              return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
            }
            if (from === "2026-10-01") monthCalls += 1;
            return new Response("gateway error", { status: 500 });
          }
          if (from === DAY2) {
            return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
          }
          if (from === "2026-10-06") {
            return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
          }
          if (from === "2026-10-01") {
            monthCalls += 1;
            return [{ model: "provider/month-d2", request_count: 15, input_tokens: 150, output_tokens: 60, total_cost: 40.0 }];
          }
          return [];
        },
      });
      const gateway = startFakeGateway([], { usage: fake.handler });
      stop = () => {
        releaseDay2Week();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const env = {
        ...usageEnv(gateway.baseUrl, clock),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
      };

      session = await TmuxSession.create({ env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");

      await session.waitForPane(
        (pane) => monthCalls >= 1 && pane.includes("AI Gateway error") && /7d\s+\$11\.00/.test(pane),
        TIMEOUT,
      );
      await session.sendKeys("Tab");
      await session.waitForText("[today]", TIMEOUT);
      await session.sendKeys("Tab");
      const day1Pane = await session.waitForText("provider/week-d1", TIMEOUT);
      expect(day1Pane).toContain("[7d]");

      // Start Day 2 fetch, step clock back to Day 1 while Day 2 7d is in flight, then release Day 2 7d.
      phase = "day2-back";
      writeUsageClock(clock, USAGE_NOW_MS);
      await session.sendHexBytes(["12"]);
      await day2WeekSeenGate;
      writeUsageClock(clock, DAY1_MS);
      releaseDay2Week();

      const afterBackJump = await session.waitForPane(
        (pane) => monthCalls >= 2 && pane.includes("AI Gateway error") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(afterBackJump).toContain("provider/week-d1");
      expect(afterBackJump).not.toContain("provider/week-d2");
      expect(afterBackJump).not.toContain("$22.50");

      // Step clock forward to Day 2 and refresh: Day 2 7d and month now appear.
      phase = "day2-forward";
      writeUsageClock(clock, USAGE_NOW_MS);
      await session.sendHexBytes(["12"]);
      const recovered = await session.waitForPane(
        (pane) => monthCalls >= 3 && pane.includes("provider/week-d2") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(recovered).toMatch(/7d\s+\$23\.00/);
      expect(recovered).toMatch(/month\s+\$40\.50/);
    },
    TIMEOUT * 2,
  );

  test(
    "Ctrl+D on /usage closes it, restores the draft, and traces reason=ctrl_d",
    async () => {
      const { home, env } = start("fx-tui-usage-ctrld-close-", { report: (from) => rows(from) });
      const fxDir = join(home, ".fx");
      mkdirSync(fxDir, { recursive: true });
      writeFileSync(
        join(fxDir, "settings.json"),
        JSON.stringify({ session_titles: false, shortcuts: { "ctrl+f": "/usage" } }),
      );
      const tracePath = join(home, "trace.log");
      session = await TmuxSession.create({
        env: {
          ...env,
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input",
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendLiteralText("keep draft");
      await session.waitForText("┃ keep draft", TIMEOUT);
      await session.sendHexBytes(["06"]);
      await session.waitForText("usage  today  7d [month]", TIMEOUT);

      await session.sendHexBytes(["04"]);
      const closed = await session.waitForPane(
        (pane) => !pane.includes("usage  today") && pane.includes("┃ keep draft"),
        5_000,
      );
      expect(closed).toContain("┃ keep draft");
      expect(session.isAlive()).toBe(true);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("usage menu closed and its query cleared reason=ctrl_d ");
    },
    TIMEOUT,
  );

  test(
    "2125_E1: /usage with unwritable cache drops Day 2 month after clock moves back to Day 1 and month returns 500",
    async () => {
      const DAY_MS = 24 * 60 * 60 * 1000;
      const DAY1_MS = USAGE_NOW_MS - DAY_MS;
      const DAY1 = utcDate(DAY1_MS);
      const DAY2 = TODAY;
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-unwritable-"));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      // Block ~/.fx/usage-cache with a regular file so Day 2 lives only in memory.
      writeFileSync(join(home, ".fx", "usage-cache"), "not-a-directory\n");
      const clock = join(root, "clock");
      writeUsageClock(clock, USAGE_NOW_MS);

      let phase: "day2" | "day1" = "day2";
      let monthCalls = 0;
      const fake = usageFake({
        report: (from) => {
          if (phase === "day2") {
            if (from === DAY2) {
              return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
            }
            if (from === "2026-10-06") {
              return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
            }
            if (from === "2026-10-01") {
              monthCalls += 1;
              return [{ model: "provider/month-d2", request_count: 15, input_tokens: 150, output_tokens: 60, total_cost: 40.0 }];
            }
            return [];
          }
          if (from === DAY1) {
            return [{ model: "provider/day1-today", request_count: 1, input_tokens: 10, output_tokens: 5, total_cost: 1.0 }];
          }
          if (from === "2026-10-05") {
            return [{ model: "provider/week-d1", request_count: 4, input_tokens: 40, output_tokens: 10, total_cost: 10.0 }];
          }
          if (from === "2026-10-01") monthCalls += 1;
          return new Response("gateway error", { status: 500 });
        },
      });
      const gateway = startFakeGateway([], { usage: fake.handler });
      stop = () => {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const env = {
        ...usageEnv(gateway.baseUrl, clock),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
      };

      session = await TmuxSession.create({ env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const day2Pane = await session.waitForPane(
        (pane) => monthCalls >= 1 && pane.includes("provider/month-d2") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(day2Pane).toMatch(/month\s+\$40\.50/);

      // Step clock back to Day 1 and refresh while Day 1 month fails with 500.
      phase = "day1";
      writeUsageClock(clock, DAY1_MS);
      await session.sendHexBytes(["12"]);

      const day1Pane = await session.waitForPane(
        (pane) => monthCalls >= 2 && pane.includes("AI Gateway error") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(day1Pane).toMatch(/7d\s+\$11\.00/);
      expect(day1Pane).not.toContain("provider/month-d2");
      expect(day1Pane).not.toContain("$40.50");
      expect(day1Pane).not.toContain("$40.00");

      await session.sendKeys("Tab");
      await session.waitForText("[today]", TIMEOUT);
      await session.sendKeys("Tab");
      const weekPane = await session.waitForText("provider/week-d1", TIMEOUT);
      expect(weekPane).toContain("[7d]");
      expect(weekPane).not.toContain("provider/month-d2");
    },
    TIMEOUT * 2,
  );

  test(
    "2125_E2: /usage first reopen with null in-memory entry filters future-day cache written by another fx process",
    async () => {
      const DAY_MS = 24 * 60 * 60 * 1000;
      const DAY1_MS = USAGE_NOW_MS - DAY_MS;
      const DAY2 = TODAY;
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-first-reopen-"));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const clock1 = join(root, "clock-day1");
      const clock2 = join(root, "clock-day2");
      writeUsageClock(clock1, DAY1_MS);
      writeUsageClock(clock2, USAGE_NOW_MS);

      let allowDay2 = false;
      const fake = usageFake({
        report: (from) => {
          if (!allowDay2) return new Response("gateway error", { status: 500 });
          if (from === DAY2) {
            return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
          }
          if (from === "2026-10-06") {
            return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
          }
          if (from === "2026-10-01") {
            return [{ model: "provider/month-d2", request_count: 15, input_tokens: 150, output_tokens: 60, total_cost: 40.0 }];
          }
          return [];
        },
      });
      const gateway = startFakeGateway([], { usage: fake.handler });
      stop = () => {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const baseEnv = {
        ...usageEnv(gateway.baseUrl, clock1),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
      };

      session = await TmuxSession.create({ env: baseEnv });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      await session.waitForPane(
        (pane) => pane.includes("AI Gateway error") && !pane.includes("updating"),
        TIMEOUT,
      );
      await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);

      // Another fx process writes Day 2's cache file while its clock is Day 2.
      allowDay2 = true;
      const seedProc = bunSpawnFx(["usage", "--period", "month"], {
        env: fxChildEnv({
          ...usageEnv(gateway.baseUrl, clock2),
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "e2e-usage-key",
          FX_SOUND: "0",
        }),
        stdout: "pipe",
        stderr: "pipe",
      });
      const [seedOut, seedCode] = await Promise.all([new Response(seedProc.stdout).text(), seedProc.exited]);
      expect(seedCode).toBe(0);
      expect(seedOut).toContain("provider/month-d2");

      // Reopen /usage in the Day 1 process while Day 1 gateway still fails: first reopen must not flash Day 2.
      allowDay2 = false;
      await session.sendText("/usage");
      const reopened = await session.waitForPane(
        (pane) =>
          (pane.includes("(press ctrl+r to retry)") || pane.includes("period")) &&
          pane.includes("AI Gateway error") &&
          !pane.includes("updating"),
        TIMEOUT,
      );
      expect(reopened).toContain("(press ctrl+r to retry)");
      expect(reopened).not.toContain("provider/month-d2");
      expect(reopened).not.toContain("provider/week-d2");
      expect(reopened).not.toContain("$40.50");
      expect(reopened).not.toContain("$40.00");
      expect(reopened).not.toContain("$22.50");
    },
    TIMEOUT * 2,
  );

  test(
    "2236_E1: /usage with unwritable cache drops Day 2 month after clock moves back to Day 1 and today returns 500",
    async () => {
      const DAY_MS = 24 * 60 * 60 * 1000;
      const DAY1_MS = USAGE_NOW_MS - DAY_MS;
      const DAY1 = utcDate(DAY1_MS);
      const DAY2 = TODAY;
      const root = mkdtempSync(join(tmpdir(), "fx-tui-usage-today500-"));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      // Block ~/.fx/usage-cache with a regular file so Day 2 lives only in memory.
      writeFileSync(join(home, ".fx", "usage-cache"), "not-a-directory\n");
      const clock = join(root, "clock");
      writeUsageClock(clock, USAGE_NOW_MS);

      let phase: "day2" | "day1" = "day2";
      let day1TodayCalls = 0;
      const fake = usageFake({
        report: (from) => {
          if (phase === "day2") {
            if (from === DAY2) {
              return [{ model: "provider/day2-today", request_count: 2, input_tokens: 10, output_tokens: 5, total_cost: 0.5 }];
            }
            if (from === "2026-10-06") {
              return [{ model: "provider/week-d2", request_count: 6, input_tokens: 60, output_tokens: 20, total_cost: 22.5 }];
            }
            if (from === "2026-10-01") {
              return [{ model: "provider/month-d2", request_count: 15, input_tokens: 150, output_tokens: 60, total_cost: 40.0 }];
            }
            return [];
          }
          if (from === DAY1) day1TodayCalls += 1;
          return new Response("gateway error", { status: 500 });
        },
      });
      const gateway = startFakeGateway([], { usage: fake.handler });
      stop = () => {
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      };
      const env = {
        ...usageEnv(gateway.baseUrl, clock),
        HOME: realpathSync(home),
        AI_GATEWAY_API_KEY: "e2e-usage-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
      };

      session = await TmuxSession.create({ env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/usage");
      const day2Pane = await session.waitForPane(
        (pane) => pane.includes("provider/month-d2") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(day2Pane).toMatch(/month\s+\$40\.50/);

      // Step clock back to Day 1 and refresh while Day 1 today fails with 500 (no partial entry).
      phase = "day1";
      writeUsageClock(clock, DAY1_MS);
      await session.sendHexBytes(["12"]);

      const day1Pane = await session.waitForPane(
        (pane) => day1TodayCalls >= 1 && pane.includes("AI Gateway error") && !pane.includes("updating"),
        TIMEOUT,
      );
      expect(day1Pane).toContain("(press ctrl+r to retry)");
      expect(day1Pane).not.toContain("provider/month-d2");
      expect(day1Pane).not.toContain("provider/week-d2");
      expect(day1Pane).not.toContain("$40.50");
      expect(day1Pane).not.toContain("$40.00");
      expect(day1Pane).not.toContain("$22.50");
    },
    TIMEOUT * 2,
  );
});
