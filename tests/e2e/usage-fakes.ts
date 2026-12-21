// Loopback fakes for /usage and `fx usage`. One handler answers every usage
// read fx makes, so a single fake gateway serves chat, models, and usage:
// AI Gateway's /v1/report and Token Pass credits, the Vercel usage-report
// budget, ChatGPT's Codex usage, and the Grok CLI proxy. Every name and token
// here is synthetic.

import { generateKeyPairSync } from "crypto";
import { chmodSync, mkdirSync, writeFileSync } from "fs";
import { join } from "path";

/** Mon Oct 12 2026 15:30 UTC: the 12th, so the month has finished days. */
export const USAGE_NOW_MS = Date.UTC(2026, 9, 12, 15, 30);
export const DAY_MS = 24 * 60 * 60 * 1000;

export type ReportRow = {
  model: string;
  request_count: number;
  input_tokens: number;
  output_tokens: number;
  total_cost: number;
};

export type UsageRequest = {
  path: string;
  query: URLSearchParams;
  authorization: string | null;
  team: string | null;
  chatgptAccount: string | null;
  grokUser: string | null;
  dpop: string | null;
  apiKey: string | null;
};

type Answer = object | Response;

export type UsageFakeOptions = {
  /** Rows for one `/v1/report` range, by its UTC start and end dates. */
  report?: (start: string, end: string) => ReportRow[] | Response | Promise<ReportRow[] | Response>;
  budget?: Answer;
  codex?: { usage?: Answer; profile?: Answer; breakdown?: Answer };
  grok?: { billing?: Answer; settings?: Answer };
  google?: { usage?: Answer | (() => Answer | Promise<Answer>) };
  /**
   * The `/coding-agent/v1/credits` answer, which carries the team's Token
   * Pass. Unset, the route is not served, so the request gets the fake
   * gateway's 404 and is not recorded.
   */
  tokenPass?: Answer | (() => Answer | Promise<Answer>);
};

export function usageFake(options: UsageFakeOptions = {}) {
  const requests: UsageRequest[] = [];
  const reply = (value: Answer | undefined) =>
    value === undefined
      ? new Response("not found", { status: 404 })
      : value instanceof Response
      ? value.clone()
      : Response.json(value);
  const handler = async (url: URL, request: Request): Promise<Response | null> => {
    const routes: Record<string, () => Response | Promise<Response>> = {
      "/v1/report": async () => {
        const rows = (await options.report?.(
          url.searchParams.get("start_date") ?? "",
          url.searchParams.get("end_date") ?? "",
        )) ?? [];
        return rows instanceof Response ? rows : Response.json({ results: rows });
      },
      "/ai-gateway/usage-report": () => reply(options.budget ?? { users: [] }),
      "/backend-api/wham/usage": () => reply(options.codex?.usage),
      "/backend-api/wham/profiles/me": () => reply(options.codex?.profile),
      "/backend-api/wham/usage/daily-token-usage-breakdown": () =>
        reply(options.codex?.breakdown),
      "/billing": () => reply(options.grok?.billing),
      "/settings": () => reply(options.grok?.settings),
      "/v1alpha:getUsagePerUserQuota": async () => {
        const answer = options.google?.usage;
        return reply(typeof answer === "function" ? await answer() : answer);
      },
    };
    const tokenPass = options.tokenPass;
    if (tokenPass !== undefined) {
      routes["/coding-agent/v1/credits"] = async () =>
        reply(typeof tokenPass === "function" ? await tokenPass() : tokenPass);
    }
    const route = routes[url.pathname];
    if (!route) return null;
    requests.push({
      path: url.pathname,
      query: url.searchParams,
      authorization: request.headers.get("authorization"),
      team: request.headers.get("x-vercel-ai-gateway-team"),
      chatgptAccount: request.headers.get("chatgpt-account-id"),
      grokUser: request.headers.get("x-userid"),
      dpop: request.headers.get("dpop"),
      apiKey: request.headers.get("x-goog-api-key"),
    });
    return route();
  };
  return {
    handler,
    requests,
    /** The `start..end` range of every `/v1/report` read, in order. */
    reportRanges() {
      return requests
        .filter((request) => request.path === "/v1/report")
        .map((request) =>
          `${request.query.get("start_date")}..${request.query.get("end_date")}`
        );
    },
  };
}

/**
 * A credits reply with the team's Token Pass, as AI Gateway sends it: `pass`
 * null is a team without one. The default is the $5 plan at 15:30 UTC on
 * USAGE_NOW_MS's day: a quarter of the 5-hour window used, resetting at 17:40.
 */
export function tokenPassCreditsBody(pass: Record<string, unknown> | null = tokenPassBase()) {
  return { balance: "0", total_used: "0", token_pass: pass };
}

export function tokenPassBase(window: Record<string, unknown> | null = {
  limit: "1",
  used: "0.25",
  started_at: "2026-10-12T12:40:00.000Z",
  resets_at: "2026-10-12T17:40:00.000Z",
}) {
  return { granted: "5", remaining: "3.75", resets_at: "2026-11-01T00:00:00.000Z", window };
}

/** Points every usage origin at `baseUrl` and pins `/usage`'s clock. */
export function usageEnv(baseUrl: string, clockFile: string) {
  return {
    FX_GATEWAY_BASE_URL: baseUrl,
    FX_TEST_CHATGPT_ORIGIN: baseUrl,
    FX_TEST_GROK_ORIGIN: baseUrl,
    FX_TEST_GEMINI_BASE_URL: baseUrl,
    FX_TEST_USAGE_CLOCK_FILE: clockFile,
    FX_DISABLE_KEYCHAIN: "1",
  };
}

export function writeUsageClock(path: string, ms: number): void {
  writeFileSync(path, `${ms}\n`);
}

/** `2026-10-12` for a time in milliseconds. */
export function utcDate(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10);
}

function writePrivate(home: string, name: string, value: object): void {
  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);
  const path = join(fxDir, name);
  writeFileSync(path, JSON.stringify(value) + "\n", { mode: 0o600 });
  chmodSync(path, 0o600);
}

export function writeChatGptLogin(home: string, accountId = "acct_e2e"): void {
  const claims = Buffer.from(JSON.stringify({
    "https://api.openai.com/auth": { chatgpt_account_id: accountId },
  })).toString("base64url");
  writePrivate(home, "chatgpt-auth.json", {
    version: 1,
    access_token: `header.${claims}.signature`,
    refresh_token: "chatgpt-refresh",
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    account_id: accountId,
  });
}

export function writeGrokLogin(home: string, accountId = "acct_grok_e2e"): void {
  writePrivate(home, "grok-auth.json", {
    version: 1,
    access_token: "grok-access-e2e",
    refresh_token: "grok-refresh",
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    account_id: accountId,
  });
}

export function writeGoogleLogin(
  home: string,
  accountSub = "acct_google_e2e",
  accessToken = "ya29.google-e2e",
): void {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const nowS = Math.floor(Date.now() / 1000);
  writePrivate(home, "google-auth.json", {
    schema_version: 1,
    active_account_sub: accountSub,
    accounts: {
      [accountSub]: {
        subject: accountSub,
        email: `${accountSub}@example.com`,
        client_id: "test-google-client-id",
        refresh_token: "1//google-refresh-e2e",
        refresh_token_expires_at_s: nowS + 86400,
        access_token: accessToken,
        access_token_expires_at_s: nowS + 3600,
        dpop_private_key: privateKey.export({ format: "jwk" }).d,
        granted_scopes: ["https://www.googleapis.com/auth/generative-language.peruserquota"],
      },
    },
  });
}

/** A Pro plan: a 5-hour and a weekly window, credits, no spend limit hit. */
export function codexUsageBody(nowMs = USAGE_NOW_MS) {
  const seconds = Math.floor(nowMs / 1000);
  return {
    plan_type: "pro",
    rate_limit: {
      allowed: true,
      limit_reached: false,
      primary_window: {
        used_percent: 42,
        limit_window_seconds: 18_000,
        reset_after_seconds: 7_200,
        reset_at: seconds + 7_200,
      },
      secondary_window: {
        used_percent: 18,
        limit_window_seconds: 604_800,
        reset_after_seconds: 3 * 86_400,
        reset_at: seconds + 3 * 86_400,
      },
    },
    credits: { has_credits: true, unlimited: false, balance: "12.40" },
    spend_control: { reached: false, individual_limit: null },
  };
}

export function codexProfileBody(nowMs = USAGE_NOW_MS) {
  return {
    profile: { username: "samdoe12345", display_name: "samdoe" },
    stats: {
      lifetime_tokens: 9_000_000,
      peak_daily_tokens: 700_000,
      current_streak_days: 4,
      longest_streak_days: 9,
      total_threads: 120,
      longest_running_turn_sec: 5_400,
      fast_mode_usage_percentage: 25,
      most_used_reasoning_effort: "high",
      most_used_reasoning_effort_percentage: 60,
      daily_usage_buckets: [
        { start_date: utcDate(nowMs), tokens: 40_000 },
        { start_date: utcDate(nowMs - DAY_MS), tokens: 60_000 },
      ],
    },
    metadata: { stats_as_of: utcDate(nowMs) },
  };
}

export function codexBreakdownBody(nowMs = USAGE_NOW_MS) {
  return {
    data: [
      {
        date: utcDate(nowMs),
        product_surface_usage_values: { cli: 6, desktop_app: 4 },
        models: [
          { model: "gpt-e2e-large", speed: "fast", credits: 7 },
          { model: "gpt-e2e-small", speed: "standard", credits: 3 },
        ],
      },
    ],
    units: "percent",
    group_by: "day",
  };
}

/** SuperGrok Heavy: 63% of the week, two products, credits, pay as you go. */
export function grokBillingBody(nowMs = USAGE_NOW_MS) {
  const at = (offsetMs: number) => new Date(nowMs + offsetMs).toISOString();
  return {
    config: {
      creditUsagePercent: 63.4,
      currentPeriod: {
        type: "USAGE_PERIOD_TYPE_WEEKLY",
        start: at(-4 * DAY_MS),
        end: at(2 * DAY_MS + 5 * 60 * 60 * 1000),
      },
      productUsage: [
        { product: "PRODUCT_GROK_BUILD", usagePercent: 41.2 },
        { product: "PRODUCT_CHAT", usagePercent: 15.8 },
      ],
      prepaidBalance: { val: -1250 },
      onDemandUsed: { val: 300 },
      onDemandCap: { val: 10000 },
    },
  };
}

export function grokSettingsBody() {
  return {
    subscription_tier: "supergrok_heavy",
    subscription_tier_display: "SuperGrok Heavy",
    on_demand_enabled: true,
  };
}

export function googleUsageBody(nowMs = USAGE_NOW_MS) {
  const resetTime = new Date(nowMs + 19 * DAY_MS + 16 * 60 * 60 * 1000).toISOString().replace(".000Z", "Z");
  return {
    remainingPercentage: 94.9,
    resetTime,
    modelUsages: [
      { modelId: "gemini-4-hydrogen", usedPercentage: 30.0 },
      { modelId: "gemini-4-neon", usedPercentage: 70.0 },
    ],
  };
}
