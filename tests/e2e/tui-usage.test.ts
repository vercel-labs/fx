// /usage in the TUI against loopback fakes for AI Gateway, ChatGPT (Codex),
// and the Grok CLI proxy. The clock is pinned so day ranges are exact.

import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { savedSessionIds, sessionDir } from "./saved-sessions";
import { fakeGatewaySse, startDynamicFakeGateway, startFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";
import { rotateFxLogin, startFakeIssuer, writeFxLogin } from "./fx-login-fakes";
import {
  codexBreakdownBody,
  codexProfileBody,
  codexUsageBody,
  grokBillingBody,
  grokSettingsBody,
  type ReportRow,
  USAGE_NOW_MS,
  usageEnv,
  usageFake,
  type UsageFakeOptions,
  utcDate,
  writeChatGptLogin,
  writeGrokLogin,
  writeUsageClock,
} from "./usage-fakes";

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

function start(prefix: string, options: UsageFakeOptions) {
  const root = mkdtempSync(join(tmpdir(), prefix));
  const home = join(root, "home");
  mkdirSync(home);
  const clock = join(root, "clock");
  writeUsageClock(clock, USAGE_NOW_MS);
  const fake = usageFake(options);
  const gateway = startFakeGateway([], { usage: fake.handler });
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
      const month = await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      expect(month).toContain("API key (AI_GATEWAY_API_KEY) · updated");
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
      const today = await session.waitForText("Usage 1  [today]  7d  month", TIMEOUT);
      expect(today).not.toContain("provider/month");
      await session.sendKeys("Tab");
      const week = await session.waitForText("Usage 2  today  [7d]  month", TIMEOUT);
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
      await session.waitForText("Usage 2  today  [7d]  month", TIMEOUT);
      expect(fake.reportRanges()).toHaveLength(4);
      const pane = await session.capturePane();
      expect(pane).not.toContain("e2e-usage-key");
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
      const month = await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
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
      expect(pane).toContain("Usage 2  today  7d  [month]");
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
      expect(pane).toContain("Usage 2");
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
    "API key /usage shows This session tokens and cost, status line shows them when enabled, and missing cost shows unknown across resume",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-tui-session-usage-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(home);
      mkdirSync(workspace);
      const clock = join(root, "clock");
      writeUsageClock(clock, USAGE_NOW_MS);
      const fake = usageFake({ report: (from) => rows(from) });
      let step = 0;
      const gateway = startDynamicFakeGateway(
        async () => {
          step += 1;
          if (step === 1) {
            return fakeGatewaySse([
              { type: "text-delta", id: "t1", delta: "STEP_ONE_OK" },
              {
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: {
                  inputTokens: { total: 1200, cacheRead: 300, cacheWrite: 100 },
                  outputTokens: { total: 400 },
                },
                providerMetadata: { gateway: { cost: "0.0012" } },
              },
            ]);
          }
          if (step === 2) {
            return fakeGatewaySse([
              { type: "text-delta", id: "t2", delta: "STEP_TWO_OK" },
              {
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: {
                  inputTokens: { total: 800, cacheRead: 200 },
                  outputTokens: { total: 100 },
                },
                providerMetadata: { gateway: { cost: "0.0008" } },
              },
            ]);
          }
          return fakeGatewaySse([
            { type: "text-delta", id: "t3", delta: "STEP_THREE_NO_COST" },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: {
                inputTokens: { total: 500, cacheRead: 100 },
                outputTokens: { total: 100 },
              },
            },
          ]);
        },
        { usage: fake.handler },
      );
      stop = () => {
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

      session = await TmuxSession.create({ cwd: realpathSync(workspace), env });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("first prompt");
      await session.waitForText("STEP_ONE_OK", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("second prompt");
      await session.waitForText("STEP_TWO_OK", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      // Off by default: status line does not show session usage yet.
      const beforeEnable = await session.capturePane();
      expect(beforeEnable).not.toContain("3.1k tok");
      expect(beforeEnable).not.toContain("$0.0020");

      // /usage shows "This session" at the top above the account period table.
      await session.sendText("/usage");
      const usagePane = await session.waitForText("This session", TIMEOUT);
      expect(usagePane).toContain("Usage 2  today  7d  [month]");
      expect(usagePane.indexOf("This session")).toBeLessThan(usagePane.indexOf("period"));
      expect(usagePane).toMatch(/total\s+2\.0K\s+500\s+600\s+\$0\.0020/);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("This session"), TIMEOUT);

      // Enable the status line segment via /statusline session_usage.
      await session.sendText("/statusline session_usage");
      await session.waitForText("session_usage: on", TIMEOUT);
      await session.waitForPane((pane) => pane.includes("3.1k tok") && pane.includes("$0.0020"), TIMEOUT);

      // Quit and resume: totals and cost survive resume.
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        cmd: `${FX_BIN} -c`,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await session.waitForPane((pane) => pane.includes("3.1k tok") && pane.includes("$0.0020"), TIMEOUT);

      // Next step has no gateway cost: cost becomes unknown, never 0.
      await session.sendText("third prompt without cost");
      await session.waitForText("STEP_THREE_NO_COST", TIMEOUT);
      await session.waitForPane((pane) => pane.includes("3.8k tok") && pane.includes("cost unknown"), TIMEOUT);
      await session.sendText("/usage");
      const unknownPane = await session.waitForText("This session", TIMEOUT);
      expect(unknownPane).toMatch(/total\s+2\.5K\s+600\s+700\s+cost unknown/);

      // Quit, start a fresh process without -c, and pick the saved session via /resume.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("This session"), TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
      await session.kill();
      session = null;

      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        env,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/resume");
      await session.waitForPane(
        (pane) => pane.includes("Sessions") && pane.includes("first prompt"),
        TIMEOUT,
      );
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => pane.includes("STEP_THREE_NO_COST") && pane.includes("3.8k tok") && pane.includes("cost unknown"),
        TIMEOUT,
      );
      await session.sendText("/usage");
      const pickedPane = await session.waitForText("This session", TIMEOUT);
      expect(pickedPane).toMatch(/total\s+2\.5K\s+600\s+700\s+cost unknown/);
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
      const pane80 = await session.waitForText("Usage 14  today  7d  [month]", TIMEOUT);
      expect(pane80).toContain("Usage 14  today  7d  [month]     API key (AI_GATEWAY_API_KEY) · updated just now");
      expect(pane80).toContain("4 more");
      expect(pane80).toContain("↑↓ navigate     tab period     enter detail     ctrl+r refresh     esc close");
      expect(pane80).not.toContain("❯");

      await session.sendHexBytes(["6f", "70"]);
      const filtered80 = await session.waitForText("Usage 4  today  7d  [month]", TIMEOUT);
      expect(filtered80).toContain("┃ op");
      expect(filtered80).toContain("anthropic/claude-opus-4-6");
      expect(filtered80).toContain("openai/gpt-5");
      expect(filtered80).toContain("anthropic/claude-sonnet-4-5");
      expect(filtered80).toContain("openai/gpt-5-pro");
      expect(filtered80).not.toContain("4 more");

      await session.resizeWindow(50, 34, 400);
      const filtered50 = await session.waitForText("↑↓ move  tab period  enter detail  ctrl+r  esc", TIMEOUT);
      expect(filtered50).toContain("Usage 4  today  7d  [month]");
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
        (pane) => pane.includes("Usage 4  today  7d  [month]") && !pane.includes("model 3 of 4"),
        TIMEOUT,
      );
      expect(back).toContain("┃ op");
      // Esc 2: close /usage and clear the query.
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Usage 4") && !pane.includes("┃ op"), TIMEOUT);
    },
    TIMEOUT * 2,
  );

  test(
    "corrupt saved set usage shows unknown totals and cost across resume and later steps",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-tui-corrupt-usage-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ status_line: { session_usage: true } }),
      );
      const clock = join(root, "clock");
      writeUsageClock(clock, USAGE_NOW_MS);
      const fake = usageFake({ report: (from) => rows(from) });
      let step = 0;
      const gateway = startDynamicFakeGateway(
        async () => {
          step += 1;
          if (step === 1) {
            return fakeGatewaySse([
              { type: "text-delta", id: "t1", delta: "SEED_OK" },
              {
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: { inputTokens: { total: 200 }, outputTokens: { total: 50 } },
                providerMetadata: { gateway: { cost: "0.0010" } },
              },
            ]);
          }
          return fakeGatewaySse([
            { type: "text-delta", id: "t2", delta: "AFTER_CORRUPT_OK" },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 500 }, outputTokens: { total: 100 } },
              providerMetadata: { gateway: { cost: "0.0020" } },
            },
          ]);
        },
        { usage: fake.handler },
      );
      stop = () => {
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

      session = await TmuxSession.create({ cwd: realpathSync(workspace), env });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("seed prompt");
      await session.waitForText("SEED_OK", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
      await session.kill();
      session = null;

      // Append a valid CRC32C-sealed `set usage` record with a string input_tokens.
      const realHome = realpathSync(home);
      const [id] = savedSessionIds(realHome);
      expect(id).toBeDefined();
      const logPath = join(sessionDir(realHome, id!), "log.jsonl");
      const rawLog = readFileSync(logPath, "utf8");
      const lastLine = JSON.parse(rawLog.trimEnd().split("\n").at(-1)!);
      const crcTable = new Uint32Array(256);
      for (let n = 0; n < 256; n += 1) {
        let c = n;
        for (let k = 0; k < 8; k += 1) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1;
        crcTable[n] = c >>> 0;
      }
      const crc32c = (bytes: Uint8Array) => {
        let crc = 0xffffffff;
        for (const byte of bytes) crc = crcTable[(crc ^ byte) & 0xff]! ^ (crc >>> 8);
        return ((crc ^ 0xffffffff) >>> 0).toString(16).padStart(8, "0");
      };
      const head = `{"v":1,"seq":${lastLine.seq + 1},"ts":${(lastLine.ts ?? Date.now()) + 1},"kind":"set","key":"usage","value":{"input_tokens":"lots"}`;
      const corruptLine = `${head},"crc":"${crc32c(Buffer.from(head))}"}`;
      writeFileSync(logPath, `${rawLog.trimEnd()}\n${corruptLine}\n`);

      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        cmd: `${FX_BIN} -c`,
        env,
      });
      await session.waitForComposer(TIMEOUT);
      const footerBefore = await session.capturePane();
      expect(footerBefore).toContain("usage unknown");
      await session.sendText("/usage");
      const resumedUsage = await session.waitForText("period", TIMEOUT);
      expect(resumedUsage).toContain("This session");
      expect(resumedUsage).toMatch(/total\s+unknown\s+unknown\s+unknown\s+cost unknown/);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("This session"), TIMEOUT);

      // Sending one more prompt must not display partial token or cost totals.
      await session.sendText("after corrupt");
      await session.waitForText("AFTER_CORRUPT_OK", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const footerAfter = await session.capturePane();
      expect(footerAfter).toContain("usage unknown");
      expect(footerAfter).not.toContain("600 tok");
      await session.sendText("/usage");
      const usageAfter = await session.waitForText("This session", TIMEOUT);
      expect(usageAfter).toMatch(/total\s+unknown\s+unknown\s+unknown\s+cost unknown/);
      expect(usageAfter).not.toMatch(/total\s+500/);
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
      expect(opened).toContain("Usage 2  today  7d  [month]");
      expect(opened).not.toContain(draft);
      expect(opened).not.toContain("No matching models");

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period") && pane.includes(draft), TIMEOUT);

      // Typed /usage with an empty composer still closes cleanly to an empty composer.
      await session.sendKeys("C-u");
      await session.waitForPane((pane) => !pane.includes(draft), TIMEOUT);
      await session.sendText("/usage");
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("tab period") && !pane.includes(draft), TIMEOUT);
    },
    TIMEOUT,
  );

  test(
    "FXC-1930: one Esc closes /usage with a typed query and gives back the draft it set aside",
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      await session.sendLiteralText("/provider codex");
      await session.waitForText("┃ /provider codex", TIMEOUT);
      await session.sendKeys("Right");
      await session.sendKeys("Tab");
      const pane = await session.waitForText("Usage 0  [today]  7d  month", 5_000);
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
        cmd: `${FX_BIN} --instances 2`,
        env: { ...env, AI_GATEWAY_API_KEY: "e2e-usage-key" },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/usage");
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      await session.sendLiteralText("op");
      await session.waitForText("┃ op", TIMEOUT);
      await session.sendHexBytes(["18"]);
      await session.waitForText("Agents 2", 5_000);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("Agents 2"), 5_000);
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      const pasteBytes = Buffer.from("\x1b[200~$demo\x1b[201~", "utf8");
      await session.sendHexBytes(Array.from(pasteBytes, (b) => b.toString(16).padStart(2, "0")));
      await session.waitForText("┃ $demo", 5_000);
      await session.sendKeys("Tab");
      const switched = await session.waitForText("Usage 0  [today]  7d  month", 5_000);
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);

      // The exit hint used to replace only the hint row while /usage stayed
      // open, so the menu looked closed and came back when the hint timed out.
      await session.sendHexBytes(["03"]);
      const closed = await session.waitForPane(
        (pane) => !pane.includes("Usage 2  today") && pane.includes("┃ keep draft"),
        5_000,
      );
      expect(closed).not.toContain("press ctrl+c again to exit");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("usage menu closed and its query cleared reason=ctrl_c ");
      expect(trace).not.toContain("ctrl_c_exit_hint_armed");

      // Typing goes to the draft, not to a /usage search.
      await session.sendLiteralText("!");
      const typed = await session.waitForText("┃ keep draft!", 5_000);
      expect(typed).not.toContain("Usage 2  today");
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);

      await session.sendHexBytes(["03"]);
      const closed = await session.waitForPane(
        (pane) => !pane.includes("Usage 2  today") && !pane.includes("press ctrl+c again to exit"),
        5_000,
      );
      expect(closed).toContain("┃");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=ctrl_c_exit_disarmed reason=usage_menu");
      expect(trace).toContain("usage menu closed and its query cleared reason=ctrl_c ");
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      await session.sendLiteralText("gpt");
      await session.waitForText("Usage 1  today  7d  [month]", TIMEOUT);
      await session.sendHexBytes(["03"]);
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);
      await session.sendKeys("Enter");
      const detail = await session.waitForText("Usage: openai/gpt-5", 5_000);
      expect(detail).toContain("model 2 of 2");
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
      await session.waitForText("Usage 2  today  7d  [month]", TIMEOUT);

      releaseFail();
      const restored = await session.waitForPane(
        (pane) => !pane.includes("tab period") && pane.includes("restore my failed prompt"),
        5_000,
      );
      expect(restored).toContain("restore my failed prompt");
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

      const seedProc = Bun.spawn([FX_BIN, "usage", "--period", "month"], {
        env,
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
});
