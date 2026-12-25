import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { SeededRng } from "./net-sandbox/prng";
import {
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayPermissionDecision,
  fakeGatewayTitleDefault,
  fakeShellRun,
  TITLE_GENERATION_MARKER,
} from "./tmux-helpers";

const SESSION_MODEL = "openai/gpt-5.5";
const REVIEW_MODEL = "openai/gpt-5.6-luna";
const OVERRIDE_WITH_NONE_MODEL = "openai/custom-reviewer";
const OVERRIDE_WITHOUT_NONE_MODEL = "google/gemini-4-neon";
const DEFAULT_MODELS_PATH = "/coding-agent/v1/models";
const ALT_MODELS_PATH = "/v1/models";

const REVIEW_REASONING_FUZZ_SEED = 0x73322026;
const MAX_REASONING_OPTIONS = 16;
const VALID_EFFORT_NAME = /^[A-Za-z0-9._-]{1,64}$/;
const CHAT_MODEL_TYPES = new Set(["language", "router", "virtual"]);
const PANIC_STDERR = /panic:|reached unreachable code|SIGSEGV|SIGABRT|Segmentation fault/i;

type CapturedGatewayCall = {
  seq: number;
  method: string;
  path: string;
  specVersion: string | null;
  model: string | null;
  rawBody: string;
  body: Record<string, unknown>;
};

type ModelEntrySpec = {
  id: string;
  efforts?: unknown[];
  reasoningOptions?: unknown;
  tags?: string[];
  type?: string;
};

type ReviewTurnHandlers = {
  modelsResponse: () => Response | Promise<Response>;
  onMain: (call: CapturedGatewayCall, mainIndex: number) => Response | Promise<Response>;
  onReview?: (call: CapturedGatewayCall) => Response | Promise<Response>;
};

type ReviewTurnRecord = {
  modelsEvents: Array<{ seq: number; path: string; status: number }>;
  mainCalls: CapturedGatewayCall[];
  reviewCalls: CapturedGatewayCall[];
  titleCalls: CapturedGatewayCall[];
  unexpected: Array<{ seq: number; method: string; path: string }>;
};

type IsolatedFixture = {
  home: string;
  workspace: string;
};

function createIsolatedFixture(): IsolatedFixture {
  const home = createIsolatedTestHome();
  const workspace = join(home, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  return { home, workspace: realpathSync(workspace) };
}

function buildModelsPayload(entries: ModelEntrySpec[]) {
  return {
    object: "list",
    data: entries.map((entry) => {
      const hasReasoning = (entry.efforts && entry.efforts.length > 0) || entry.reasoningOptions !== undefined;
      const row: Record<string, unknown> = {
        id: entry.id,
        type: entry.type ?? "language",
        tags: entry.tags ?? (hasReasoning ? ["tool-use", "reasoning"] : ["tool-use"]),
        context_window: 1_000_000,
        max_tokens: 65_536,
      };
      if (entry.reasoningOptions !== undefined) {
        row.reasoning_options = entry.reasoningOptions;
      } else if (entry.efforts !== undefined) {
        row.reasoning_options = [{ type: "effort", values: entry.efforts }];
      }
      return row;
    }),
  };
}

function reviewFixtureEnv(
  fixture: IsolatedFixture,
  gateway: { baseUrl: string; chatUrl: string },
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "synthetic-auto-review",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_MODEL: undefined,
    FX_REVIEW_MODEL: undefined,
    FX_PERMISSION_MODE: "auto",
    FX_MAX_AGENT_STEPS: "4",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}${DEFAULT_MODELS_PATH}`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    ...extra,
  };
}

/// Loopback gateway serving both catalog paths, credits, and language-model
/// requests across sequential runs, releasing parked replies on reset or stop.
function startReviewGateway() {
  let seq = 0;
  let handlers: ReviewTurnHandlers = {
    modelsResponse: () => Response.json({ object: "list", data: [] }),
    onMain: () => fakeGatewayFinalText("MAIN_ANSWER_OK"),
  };
  let record: ReviewTurnRecord = {
    modelsEvents: [],
    mainCalls: [],
    reviewCalls: [],
    titleCalls: [],
    unexpected: [],
  };
  const pendingReleases = new Set<() => void>();
  const drainPending = () => {
    for (const release of pendingReleases) release();
    pendingReleases.clear();
  };

  const track = (work: Promise<Response>): Promise<Response> =>
    new Promise<Response>((resolve, reject) => {
      const release = () => resolve(new Response("gateway stopped", { status: 503 }));
      pendingReleases.add(release);
      work.then(
        (res) => {
          pendingReleases.delete(release);
          resolve(res);
        },
        (err) => {
          pendingReleases.delete(release);
          reject(err);
        },
      );
    });

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch(req) {
      const activeHandlers = handlers;
      const activeRecord = record;
      return track((async () => {
        const currentSeq = ++seq;
        const path = new URL(req.url).pathname;
        if (req.method === "GET" && (path === DEFAULT_MODELS_PATH || path === ALT_MODELS_PATH)) {
          const response = await activeHandlers.modelsResponse();
          activeRecord.modelsEvents.push({ seq: currentSeq, path, status: response.status });
          return response;
        }
        if (req.method === "GET" && path === "/coding-agent/v1/credits") {
          return Response.json({ balance: "10.00", total_used: "0.00", token_pass: null });
        }
        if (req.method === "POST" && path === "/v4/ai/language-model") {
          const rawBody = await req.text();
          const parsed = JSON.parse(rawBody) as unknown;
          if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
            throw new Error(`Expected JSON object body, got ${typeof parsed}`);
          }
          const call: CapturedGatewayCall = {
            seq: currentSeq,
            method: req.method,
            path,
            specVersion: req.headers.get("ai-language-model-specification-version"),
            model: req.headers.get("ai-language-model-id"),
            rawBody,
            body: parsed as Record<string, unknown>,
          };
          if (rawBody.includes("\"permission_decision\"")) {
            activeRecord.reviewCalls.push(call);
            return activeHandlers.onReview
              ? await activeHandlers.onReview(call)
              : fakeGatewayPermissionDecision("clear", `pd_${currentSeq}`);
          }
          if (rawBody.includes(TITLE_GENERATION_MARKER)) {
            activeRecord.titleCalls.push(call);
            return fakeGatewayTitleDefault();
          }
          const mainIndex = activeRecord.mainCalls.length;
          activeRecord.mainCalls.push(call);
          return await activeHandlers.onMain(call, mainIndex);
        }
        activeRecord.unexpected.push({ seq: currentSeq, method: req.method, path });
        return new Response("not found", { status: 404 });
      })());
    },
  });

  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    baseUrl,
    chatUrl: `${baseUrl}/v4/ai/language-model`,
    reset(next: ReviewTurnHandlers): ReviewTurnRecord {
      drainPending();
      handlers = next;
      record = { modelsEvents: [], mainCalls: [], reviewCalls: [], titleCalls: [], unexpected: [] };
      return record;
    },
    stop() {
      server.stop(true);
      drainPending();
    },
  };
}

function expectLanguageModelEnvelope(call: CapturedGatewayCall, label: string): void {
  expect(call.method, `${label} method`).toBe("POST");
  expect(call.path, `${label} path`).toBe("/v4/ai/language-model");
  expect(call.specVersion, `${label} specification version`).toBe("4");
  expect(call.body.reasoningEffort, `${label} reasoningEffort`).toBeUndefined();
  expect(call.body.reasoning_effort, `${label} reasoning_effort`).toBeUndefined();
  const providerOptions = call.body.providerOptions as Record<string, unknown> | undefined;
  if (providerOptions === undefined) return;
  expect(typeof providerOptions, `${label} providerOptions type`).toBe("object");
  expect(Array.isArray(providerOptions), `${label} providerOptions array`).toBe(false);
  expect(Object.keys(providerOptions).length, `${label} empty providerOptions`).toBeGreaterThan(0);
  for (const [vendor, value] of Object.entries(providerOptions)) {
    if (value && typeof value === "object" && !Array.isArray(value)) {
      expect(Object.keys(value as Record<string, unknown>).length, `${label} empty providerOptions.${vendor}`).toBeGreaterThan(0);
    }
  }
  const openai = providerOptions.openai as Record<string, unknown> | undefined;
  expect(openai?.reasoningEffort, `${label} openai.reasoningEffort`).toBeUndefined();
  expect(openai?.reasoning_effort, `${label} openai.reasoning_effort`).toBeUndefined();
}

function expectExplicitOpenAiPromptCache(call: CapturedGatewayCall, label: string): void {
  const providerOptions = call.body.providerOptions as Record<string, Record<string, unknown> | undefined> | undefined;
  expect(providerOptions?.openai?.promptCacheOptions, `${label} promptCacheOptions`).toEqual({ mode: "explicit" });
}

function expectModelsBefore(
  record: ReviewTurnRecord,
  status: number,
  targetSeq: number,
  label: string,
  expectedPath = DEFAULT_MODELS_PATH,
): void {
  const completed = record.modelsEvents.some(
    (event) => event.path === expectedPath && event.status === status && event.seq < targetSeq,
  );
  expect(
    completed,
    `${label}: expected ${expectedPath} status ${status} before seq ${targetSeq}, saw ${JSON.stringify(record.modelsEvents)}`,
  ).toBe(true);
}

/// Mirrors the catalog parser's first effort block, 16-option cap, default
/// filtering, and exact-match lookup for `none` on unique model IDs.
function catalogAdvertisesNone(rawBody: string, modelId: string): boolean {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    return false;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return false;
  const data = (parsed as { data?: unknown }).data;
  if (!Array.isArray(data)) return false;
  for (const item of data) {
    if (!item || typeof item !== "object" || Array.isArray(item)) continue;
    const entry = item as Record<string, unknown>;
    if (entry.id !== modelId) continue;
    if (typeof entry.type === "string" && !CHAT_MODEL_TYPES.has(entry.type.toLowerCase())) continue;
    const options = entry.reasoning_options;
    if (!Array.isArray(options)) return false;
    for (const option of options) {
      if (!option || typeof option !== "object" || Array.isArray(option)) continue;
      const opt = option as Record<string, unknown>;
      if (opt.type !== "effort" || !Array.isArray(opt.values)) continue;
      const kept: string[] = [];
      for (const raw of opt.values) {
        if (kept.length >= MAX_REASONING_OPTIONS) break;
        if (typeof raw !== "string" || !VALID_EFFORT_NAME.test(raw)) continue;
        const lower = raw.toLowerCase();
        if (lower === "auto" || lower === "adaptive" || lower === "default") continue;
        kept.push(raw);
      }
      return kept.includes("none");
    }
    return false;
  }
  return false;
}

test("fx ask auto review sends reasoning none when the reviewer model lists none", async () => {
  const gateway = startReviewGateway();
  const cases = [
    { label: "descending-tail-clear", efforts: ["high", "medium", "low", "none"], decision: "clear" as const },
    { label: "middle-clear", efforts: ["low", "none", "high"], decision: "clear" as const },
    { label: "descending-tail-caution", efforts: ["high", "medium", "low", "none"], decision: "caution" as const },
  ];
  try {
    for (const entry of cases) {
      const fixture = createIsolatedFixture();
      const marker = join(fixture.workspace, "out.txt");
      // Keep the session model distinct and without "none" so only the reviewer model's list enables it.
      const payload = buildModelsPayload([
        { id: SESSION_MODEL, efforts: ["medium", "high"] },
        { id: REVIEW_MODEL, efforts: [...entry.efforts] },
      ]);
      const finalMarker = `DONE_${entry.label}`;
      const record = gateway.reset({
        modelsResponse: () => Response.json(payload),
        onMain: (_call, mainIndex) =>
          mainIndex === 0
            ? fakeShellRun(`shell_${entry.label}`, `printf ok > ${JSON.stringify(marker)}`, { profile: "clean" })
            : fakeGatewayFinalText(finalMarker),
        onReview: (call) =>
          entry.decision === "caution"
            ? fakeGatewayHeldDecision(`pd_${call.seq}`, "synthetic caution fixture")(call.rawBody)
            : fakeGatewayPermissionDecision("clear", `pd_${call.seq}`),
      });
      try {
        const result = await runFx(
          ["ask", "--permission-mode", "auto", "--json", "--no-save", "--effort", "high", "--model", SESSION_MODEL, "write out.txt"],
          { cwd: fixture.workspace, env: reviewFixtureEnv(fixture, gateway), timeoutMs: 30_000 },
        );
        expect(result.timedOut, entry.label).toBe(false);
        expect(result.code, `${entry.label}: ${result.stderr}`).toBe(0);
        expect(result.stderr, entry.label).not.toMatch(PANIC_STDERR);
        expect(result.stdout, entry.label).toContain(finalMarker);
        expect(record.unexpected, entry.label).toEqual([]);
        expect(record.titleCalls, entry.label).toEqual([]);

        expect(record.mainCalls.length, entry.label).toBe(2);
        expectModelsBefore(record, 200, record.mainCalls[0]!.seq, `${entry.label} main[0]`);
        for (const [step, mainCall] of record.mainCalls.entries()) {
          expectLanguageModelEnvelope(mainCall, `${entry.label} main[${step}]`);
          expect(mainCall.model, `${entry.label} main[${step}]`).toBe(SESSION_MODEL);
          expect(mainCall.body.reasoning, `${entry.label} main[${step}]`).toBe("high");
        }

        expect(record.reviewCalls.length, entry.label).toBeGreaterThanOrEqual(1);
        for (const [step, reviewCall] of record.reviewCalls.entries()) {
          expectModelsBefore(record, 200, reviewCall.seq, `${entry.label} review[${step}]`);
          expectLanguageModelEnvelope(reviewCall, `${entry.label} review[${step}]`);
          expect(reviewCall.model, `${entry.label} review[${step}]`).toBe(REVIEW_MODEL);
          expect(reviewCall.body.reasoning, `${entry.label} review[${step}]`).toBe("none");
          expectExplicitOpenAiPromptCache(reviewCall, `${entry.label} review[${step}]`);
        }

        if (entry.decision === "clear") {
          expect(record.reviewCalls.length, entry.label).toBe(1);
          expect(readFileSync(marker, "utf8"), entry.label).toBe("ok");
        } else {
          expect(existsSync(marker), `${entry.label} canary file should not exist`).toBe(false);
          expect(record.mainCalls[1]!.rawBody, `${entry.label} held type`).toContain("tool_review_held");
          expect(record.mainCalls[1]!.rawBody, `${entry.label} caution reason`).toContain("review_caution");
        }
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
  } finally {
    gateway.stop();
  }
}, 60_000);

test("fx ask auto review omits reasoning when the reviewer model does not list none", async () => {
  const gateway = startReviewGateway();
  // Every default-reviewer case gives the session model "none" so the check
  // proves only the selected reviewer model's capabilities are inspected.
  const sessionWithNone = ["none", "low", "medium", "high"];
  const cases: Array<{
    label: string;
    expectedReviewerModel: string;
    reviewModelOverride?: string;
    payload: ReturnType<typeof buildModelsPayload>;
  }> = [
    {
      label: "low-high",
      expectedReviewerModel: REVIEW_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL, efforts: ["low", "high"] },
      ]),
    },
    {
      label: "minimal-low",
      expectedReviewerModel: REVIEW_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL, efforts: ["minimal", "low"] },
      ]),
    },
    {
      label: "descending-no-none",
      expectedReviewerModel: REVIEW_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL, efforts: ["high", "low"] },
      ]),
    },
    {
      label: "toggle-only",
      expectedReviewerModel: REVIEW_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL, reasoningOptions: [{ type: "toggle" }] },
      ]),
    },
    {
      label: "missing-reasoning-options",
      expectedReviewerModel: REVIEW_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL },
      ]),
    },
    {
      label: "session-lists-none-reviewer-does-not",
      expectedReviewerModel: REVIEW_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL, efforts: ["low", "medium", "high"] },
      ]),
    },
    {
      label: "override-without-none",
      expectedReviewerModel: OVERRIDE_WITHOUT_NONE_MODEL,
      reviewModelOverride: OVERRIDE_WITHOUT_NONE_MODEL,
      payload: buildModelsPayload([
        { id: SESSION_MODEL, efforts: sessionWithNone },
        { id: REVIEW_MODEL, efforts: ["high", "medium", "low", "none"] },
        { id: OVERRIDE_WITHOUT_NONE_MODEL, efforts: ["medium", "high"] },
      ]),
    },
  ];
  try {
    for (const entry of cases) {
      const fixture = createIsolatedFixture();
      const marker = join(fixture.workspace, "out.txt");
      const finalMarker = `DONE_${entry.label}`;
      const record = gateway.reset({
        modelsResponse: () => Response.json(entry.payload),
        onMain: (_call, mainIndex) =>
          mainIndex === 0
            ? fakeShellRun(`shell_${entry.label}`, `printf ok > ${JSON.stringify(marker)}`, { profile: "clean" })
            : fakeGatewayFinalText(finalMarker),
      });
      try {
        const result = await runFx(
          ["ask", "--permission-mode", "auto", "--json", "--no-save", "--effort", "high", "--model", SESSION_MODEL, "write out.txt"],
          {
            cwd: fixture.workspace,
            env: reviewFixtureEnv(fixture, gateway, {
              FX_REVIEW_MODEL: entry.reviewModelOverride,
            }),
            timeoutMs: 30_000,
          },
        );
        expect(result.timedOut, entry.label).toBe(false);
        expect(result.code, `${entry.label}: ${result.stderr}`).toBe(0);
        expect(result.stderr, entry.label).not.toMatch(PANIC_STDERR);
        expect(result.stdout, entry.label).toContain(finalMarker);
        expect(record.unexpected, entry.label).toEqual([]);
        expect(record.titleCalls, entry.label).toEqual([]);
        expect(readFileSync(marker, "utf8"), entry.label).toBe("ok");

        expect(record.mainCalls.length, entry.label).toBe(2);
        for (const [step, mainCall] of record.mainCalls.entries()) {
          expectLanguageModelEnvelope(mainCall, `${entry.label} main[${step}]`);
          expect(mainCall.model, `${entry.label} main[${step}]`).toBe(SESSION_MODEL);
          expect(mainCall.body.reasoning, `${entry.label} main[${step}]`).toBe("high");
        }

        expect(record.reviewCalls.length, entry.label).toBe(1);
        const reviewCall = record.reviewCalls[0]!;
        expectModelsBefore(record, 200, reviewCall.seq, `${entry.label} review`);
        expectLanguageModelEnvelope(reviewCall, `${entry.label} review`);
        expect(reviewCall.model, entry.label).toBe(entry.expectedReviewerModel);
        expect(reviewCall.body.reasoning, entry.label).toBeUndefined();
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
  } finally {
    gateway.stop();
  }
}, 60_000);

test("fx ask auto review honors FX_REVIEW_MODEL override capabilities", async () => {
  const gateway = startReviewGateway();
  const fixture = createIsolatedFixture();
  const marker = join(fixture.workspace, "out.txt");
  const payload = buildModelsPayload([
    { id: SESSION_MODEL, efforts: ["medium", "high"] },
    { id: REVIEW_MODEL, efforts: ["low", "high"] },
    { id: OVERRIDE_WITH_NONE_MODEL, efforts: ["high", "medium", "low", "none"] },
  ]);
  const record = gateway.reset({
    modelsResponse: () => Response.json(payload),
    onMain: (_call, mainIndex) =>
      mainIndex === 0
        ? fakeShellRun("shell_override_none", `printf ok > ${JSON.stringify(marker)}`, { profile: "clean" })
        : fakeGatewayFinalText("DONE_OVERRIDE_NONE"),
  });
  try {
    const result = await runFx(
      ["ask", "--permission-mode", "auto", "--json", "--no-save", "--effort", "high", "--model", SESSION_MODEL, "write out.txt"],
      {
        cwd: fixture.workspace,
        env: reviewFixtureEnv(fixture, gateway, {
          FX_REVIEW_MODEL: OVERRIDE_WITH_NONE_MODEL,
        }),
        timeoutMs: 30_000,
      },
    );
    expect(result.timedOut).toBe(false);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stderr).not.toMatch(PANIC_STDERR);
    expect(result.stdout).toContain("DONE_OVERRIDE_NONE");
    expect(record.unexpected).toEqual([]);
    expect(record.titleCalls).toEqual([]);
    expect(readFileSync(marker, "utf8")).toBe("ok");

    expect(record.mainCalls.length).toBe(2);
    for (const [step, mainCall] of record.mainCalls.entries()) {
      expectLanguageModelEnvelope(mainCall, `main[${step}]`);
      expect(mainCall.model).toBe(SESSION_MODEL);
      expect(mainCall.body.reasoning).toBe("high");
    }

    expect(record.reviewCalls.length).toBe(1);
    const reviewCall = record.reviewCalls[0]!;
    expectModelsBefore(record, 200, reviewCall.seq, "override review");
    expectLanguageModelEnvelope(reviewCall, "override review");
    expect(reviewCall.model).toBe(OVERRIDE_WITH_NONE_MODEL);
    expect(reviewCall.body.reasoning).toBe("none");
  } finally {
    cleanupIsolatedTestHome(fixture.home);
    gateway.stop();
  }
}, 60_000);

test("fx ask auto review reasoning matches gateway catalog across seeded random model lists", async () => {
  const rng = new SeededRng(REVIEW_REASONING_FUZZ_SEED);
  const randInt = (lo: number, hi: number) => rng.int(lo, hi);
  const pick = <T,>(items: readonly T[]): T => items[randInt(0, items.length - 1)]!;
  const shuffle = <T,>(items: readonly T[]): T[] => {
    const out = [...items];
    for (let i = out.length - 1; i > 0; i -= 1) {
      const j = randInt(0, i);
      [out[i], out[j]] = [out[j]!, out[i]!];
    }
    return out;
  };
  const effortPool = [
    "none",
    "NONE",
    "minimal",
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
    "adaptive",
    "custom-a",
    "future-tier",
    "deep",
    "auto",
    "default",
  ] as const;
  const nonNonePool = effortPool.filter((value) => value !== "none");
  const keptNonNonePool = nonNonePool.filter((value) => value !== "auto" && value !== "adaptive" && value !== "default");
  const shapes = shuffle([
    "efforts-with-none",
    "efforts-with-none",
    "efforts-with-none-dups",
    "efforts-no-none",
    "efforts-dups",
    "empty-efforts",
    "toggle-only",
    "toggle-with-none",
    "missing-opts",
    "omit-reviewer",
    "mixed-raw",
    "over-cap-efforts",
    "second-effort-block",
  ] as const);

  type FuzzCase = { label: string; status: number; rawBody: string };
  const cases: FuzzCase[] = shapes.map((shape, index) => {
    const fillerCount = randInt(1, 25);
    const entries: ModelEntrySpec[] = Array.from({ length: fillerCount }, (_, k) => ({
      id: `fuzz/model-${k}`,
    }));
    if (rng.chance(0.75)) {
      entries.splice(randInt(0, entries.length), 0, {
        id: SESSION_MODEL,
        efforts: rng.chance(0.5) ? ["none", "high"] : ["low", "high"],
      });
    }
    if (shape !== "omit-reviewer") {
      const reviewerEntry: ModelEntrySpec = { id: REVIEW_MODEL };
      if (shape === "efforts-with-none") {
        reviewerEntry.efforts = shuffle(["none", ...shuffle(nonNonePool).slice(0, randInt(1, 6))]);
      } else if (shape === "efforts-with-none-dups") {
        reviewerEntry.efforts = shuffle([
          "none",
          "none",
          "low",
          "low",
          ...Array.from({ length: randInt(1, 4) }, () => pick(effortPool)),
        ]);
      } else if (shape === "efforts-no-none") {
        reviewerEntry.efforts = shuffle(nonNonePool).slice(0, randInt(1, 5));
      } else if (shape === "efforts-dups") {
        reviewerEntry.efforts = Array.from({ length: randInt(4, 10) }, () => pick(effortPool));
      } else if (shape === "empty-efforts") {
        reviewerEntry.efforts = [];
      } else if (shape === "toggle-only") {
        reviewerEntry.reasoningOptions = [{ type: "toggle" }];
      } else if (shape === "toggle-with-none") {
        reviewerEntry.reasoningOptions = [{ type: "toggle", values: ["none"] }];
      } else if (shape === "mixed-raw") {
        reviewerEntry.reasoningOptions = [
          42,
          { type: "toggle", values: ["none"] },
          {
            type: "effort",
            values: shuffle(["bad value", 7, ...Array.from({ length: randInt(2, 6) }, () => pick(effortPool))]),
          },
        ];
      } else if (shape === "over-cap-efforts") {
        const count = randInt(MAX_REASONING_OPTIONS + 1, MAX_REASONING_OPTIONS + 4);
        const values: string[] = Array.from({ length: count }, () => pick(keptNonNonePool));
        values[randInt(MAX_REASONING_OPTIONS, count - 1)] = "none";
        reviewerEntry.efforts = values;
      } else if (shape === "second-effort-block") {
        reviewerEntry.reasoningOptions = [
          { type: "effort", values: shuffle(nonNonePool).slice(0, randInt(1, 4)) },
          { type: "effort", values: ["none", ...shuffle(nonNonePool).slice(0, 2)] },
        ];
      }
      entries.splice(randInt(0, entries.length), 0, reviewerEntry);
    }
    while (entries.length > 25) {
      const dropIndex = entries.findIndex((item) => item.id.startsWith("fuzz/"));
      if (dropIndex < 0) break;
      entries.splice(dropIndex, 1);
    }
    return {
      label: `iter-${index}-${shape}`,
      status: 200,
      rawBody: JSON.stringify(buildModelsPayload(entries)),
    };
  });
  cases.push(
    { label: "iter-13-empty-catalog", status: 200, rawBody: JSON.stringify({ object: "list", data: [] }) },
    { label: "iter-14-malformed-json", status: 200, rawBody: '{"object":"list","data":[{"id":"openai/gpt-5.6-luna"' },
    { label: "iter-15-invalid-data", status: 200, rawBody: JSON.stringify({ object: "list", data: null }) },
    { label: "iter-16-http-500", status: 500, rawBody: JSON.stringify({ error: "catalog unavailable" }) },
  );

  const gateway = startReviewGateway();
  let expectedTrueCount = 0;
  let expectedFalseCount = 0;
  try {
    for (const [index, entry] of cases.entries()) {
      const fixture = createIsolatedFixture();
      const marker = join(fixture.workspace, "out.txt");
      const modelsPath = index % 2 === 0 ? DEFAULT_MODELS_PATH : ALT_MODELS_PATH;
      const expectedNone = entry.status === 200 && catalogAdvertisesNone(entry.rawBody, REVIEW_MODEL);
      if (expectedNone) expectedTrueCount += 1;
      else expectedFalseCount += 1;
      const replyMarker = `FUZZ_OK_${index}`;
      const record = gateway.reset({
        modelsResponse: () => new Response(entry.rawBody, {
          status: entry.status,
          headers: { "content-type": "application/json" },
        }),
        onMain: (_call, mainIndex) =>
          mainIndex === 0
            ? fakeShellRun(`fuzz_shell_${index}`, `printf ok > ${JSON.stringify(marker)}`, { profile: "clean" })
            : fakeGatewayFinalText(replyMarker),
      });
      try {
        const result = await runFx(
          ["ask", "--permission-mode", "auto", "--json", "--no-save", "--model", SESSION_MODEL, `Write out.txt for case ${index}`],
          {
            cwd: fixture.workspace,
            env: reviewFixtureEnv(fixture, gateway, {
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}${modelsPath}`,
            }),
            timeoutMs: 30_000,
          },
        );
        expect(result.timedOut, entry.label).toBe(false);
        expect(result.code, `${entry.label}: ${result.stderr}`).toBe(0);
        expect(result.stderr, entry.label).not.toMatch(PANIC_STDERR);
        expect(result.stdout, entry.label).toContain(replyMarker);
        expect(record.unexpected, entry.label).toEqual([]);
        expect(record.titleCalls, entry.label).toEqual([]);
        expect(readFileSync(marker, "utf8"), entry.label).toBe("ok");

        expect(record.mainCalls.length, entry.label).toBe(2);
        for (const [step, mainCall] of record.mainCalls.entries()) {
          expectLanguageModelEnvelope(mainCall, `${entry.label} main[${step}]`);
          expect(mainCall.body.reasoning, `${entry.label} main[${step}]`).toBeUndefined();
        }

        expect(record.reviewCalls.length, entry.label).toBe(1);
        const reviewCall = record.reviewCalls[0]!;
        expectModelsBefore(record, entry.status, reviewCall.seq, `${entry.label} review`, modelsPath);
        expectLanguageModelEnvelope(reviewCall, `${entry.label} review`);
        expect(reviewCall.model, entry.label).toBe(REVIEW_MODEL);
        expect(reviewCall.body.reasoning, `${entry.label} expectedNone=${expectedNone}`).toBe(
          expectedNone ? "none" : undefined,
        );
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
    expect(expectedTrueCount).toBeGreaterThan(0);
    expect(expectedFalseCount).toBeGreaterThan(0);
  } finally {
    gateway.stop();
  }
}, 90_000);
