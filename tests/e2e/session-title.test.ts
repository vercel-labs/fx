import { expect, test } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, watch, writeFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTrace, type TraceReport } from "./trace-report";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx } from "../evals/eval-helpers";
import { endedLogLines, logLines, rootSessionIds, storeRoot } from "./saved-sessions";
import {
  bearer,
  rotateFxLogin,
  signInFxLoginToTeam,
  startFakeIssuer,
  storedFxLoginToken,
  unauthorized,
  writeFxLogin,
} from "./fx-login-fakes";
import { signInKeyedFxLogin, signOutKeyedFxLogin } from "./fx-login-store";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayTitleDefault,
  fakeShellRun,
  startDynamicFakeGateway,
  startUpgradeServer,
  TITLE_GENERATION_MARKER,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  type FakeGatewayTitleResponse,
} from "./tmux-helpers";
import { bunSpawnFx } from "./fx-spawn";

const MAIN_MODEL = "openai/gpt-5.5";
const TITLE_MODEL = "openai/gpt-5.6-luna";
const GENERATED_TITLE = "Renderer Loop Refactor";

type FixtureRoot = {
  root: string;
  home: string;
  workspace: string;
};

function createFixtureRoot(label: string, settings: string = "{}"): FixtureRoot {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-session-title-${label}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), settings);
  return { root, home, workspace: realpathSync(workspace) };
}

function startTitleAwareGateway(waitForTracePath?: string) {
  let titleSent = false;
  return startDynamicFakeGateway(async () => {
    if (waitForTracePath) {
      await waitUntil(
        () => titleSent && traceHas(waitForTracePath, "event=title_generation_done"),
        "the title task to finish before the main answer",
      );
    }
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      titleSent = true;
      return fakeGatewayFinalText(GENERATED_TITLE);
    }],
  });
}

function baseEnv(root: FixtureRoot, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: root.home,
    AI_GATEWAY_API_KEY: "synthetic-title",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_MODEL: MAIN_MODEL,
    FX_PERMISSION_MODE: "full-access",
    FX_MAX_AGENT_STEPS: "2",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
}

/// Each saved session's title: its log's newest title setting. `read` is `endedLogLines` once fx has exited.
function sessionTitles(root: FixtureRoot, read: typeof logLines = logLines): string[] {
  if (!existsSync(storeRoot(root.home))) return [];
  return rootSessionIds(root.home).flatMap((id) => {
    const title = (read(root.home, id) as any[]).filter((line) => line.kind === "set" && line.key === "title").at(-1)?.value;
    return typeof title === "string" ? [title] : [];
  });
}

function titleRequests(gateway: ReturnType<typeof startTitleAwareGateway>) {
  return gateway.titleRequests;
}

test("fx ask generates a model title for a fresh session", async () => {
  const root = createFixtureRoot("ask");
  const tracePath = join(root.root, "trace.log");
  const gateway = startTitleAwareGateway(tracePath);
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");

    const titleCalls = titleRequests(gateway);
    expect(titleCalls.length).toBe(1);
    expect(titleCalls[0].headers.get("ai-language-model-id")).toBe(TITLE_MODEL);
    expect(titleCalls[0].body).toContain("refactor the renderer loop");

    expect(sessionTitles(root, endedLogLines)).toContain(GENERATED_TITLE);

    const list = await runFx(["sessions", "--json"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    expect(list.stdout).toContain(GENERATED_TITLE);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

/// Each request's AI Gateway routing.
function gatewayRouting(body: string): { order?: string[]; only?: string[] } {
  const options = JSON.parse(body).providerOptions?.gateway ?? {};
  return { order: options.order, only: options.only };
}

// provider_strict keeps every AI Gateway request with the listed providers,
// the session title and the safety review too; the order alone stays a
// preference for the agent's own requests.
for (const strict of [false, true]) {
  test(`fx ask sends provider_order ${strict ? "with provider_strict as only on its title and its safety review too" : "on its own requests only"}`, async () => {
    const order = ["azure", "anthropic"];
    const root = createFixtureRoot(`routing-${strict}`, JSON.stringify({ provider_order: order, provider_strict: strict }));
    const marker = join(root.workspace, "reviewed.txt");
    let titleSent!: () => void;
    const titled = new Promise<void>((resolve) => (titleSent = resolve));
    let calls = 0;
    const gateway = startDynamicFakeGateway(async () => {
      calls += 1;
      if (calls > 1) return fakeGatewayFinalText("MAIN_ANSWER_OK");
      // The title goes out before the first reply, so fx ask cannot end before it.
      await titled;
      return fakeShellRun("strict_review_1", `printf reviewed > ${JSON.stringify(marker)}`);
    }, {
      models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
      titleResponses: [() => {
        titleSent();
        return fakeGatewayFinalText(GENERATED_TITLE);
      }],
    });
    try {
      const result = await runFx(["ask", "write the review marker file"], {
        cwd: root.workspace,
        env: { ...baseEnv(root, gateway), FX_PERMISSION_MODE: "auto", FX_MAX_AGENT_STEPS: "4" },
        timeoutMs: 30_000,
      });
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("MAIN_ANSWER_OK");
      expect(readFileSync(marker, "utf8")).toBe("reviewed");

      const agent = strict ? { order: undefined, only: order } : { order, only: undefined };
      const side = strict ? { order: undefined, only: order } : { order: undefined, only: undefined };
      expect(gateway.requests.map((request) => gatewayRouting(request.body))).toEqual([agent, agent]);
      expect(gateway.titleRequests.map((request) => gatewayRouting(request.body))).toEqual([side]);
      expect(gateway.classifierRequests.map((request) => gatewayRouting(request.body))).toEqual([side]);
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, 60_000);
}

// A routing value fx cannot use stops the run before any request, as the
// same value in a settings file or a flag does: under provider_strict a
// dropped list would send data past the providers the person allowed.
for (const [name, value, rule] of [
  ["FX_PROVIDER_ORDER", "a,b,c,d,e,f,g,h,i", "FX_PROVIDER_ORDER accepts comma-separated provider slugs"],
  ["FX_PROVIDER_STRICT", "maybe", "FX_PROVIDER_STRICT accepts 1, true, on, yes, 0, false, off, or no"],
  ["FX_REVIEW_MODEL", "bad\x07model", "FX_REVIEW_MODEL accepts a model id: UTF-8 text of at most 1024 bytes with no control characters"],
  ["FX_ULTRAFAST", "maybe", "FX_ULTRAFAST accepts 1, true, on, yes, 0, false, off, or no"],
  // A step limit or compaction percent fx cannot read never falls back to
  // the saved one without a word.
  ["FX_MAX_AGENT_STEPS", "many", "FX_MAX_AGENT_STEPS accepts a whole number, or 0 for no limit"],
  ["FX_AUTO_COMPACT_PERCENT", "5", "FX_AUTO_COMPACT_PERCENT accepts a whole number from 10 to 80"],
  ["FX_AUTO_COMPACT_PERCENT", "half", "FX_AUTO_COMPACT_PERCENT accepts a whole number from 10 to 80"],
] as const) {
  test(`fx ask refuses a ${name} value it cannot use before any request`, async () => {
    const root = createFixtureRoot(`refused-${name}`, JSON.stringify({ provider_order: ["azure"], provider_strict: true }));
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("MAIN_ANSWER_OK"), {
      models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    });
    try {
      const result = await runFx(["ask", "write the review marker file"], {
        cwd: root.workspace,
        env: { ...baseEnv(root, gateway), [name]: value },
        timeoutMs: 30_000,
      });
      expect(result.code).toBe(1);
      expect(result.stderr).toContain(rule);
      expect(result.stdout).not.toContain("MAIN_ANSWER_OK");
      expect(gateway.requests).toEqual([]);
      expect(gateway.titleRequests).toEqual([]);
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, 60_000);
}

// Text with commas and no provider names no list. With no saved list,
// provider_strict would send every request with no restriction at all.
for (const value of [",", ",,,", " , , "]) {
  test(`fx ask refuses FX_PROVIDER_ORDER=${JSON.stringify(value)} under FX_PROVIDER_STRICT before any request`, async () => {
    const root = createFixtureRoot("refused-empty-order");
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("MAIN_ANSWER_OK"), {
      models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    });
    try {
      const result = await runFx(["ask", "hello"], {
        cwd: root.workspace,
        env: { ...baseEnv(root, gateway), FX_PROVIDER_ORDER: value, FX_PROVIDER_STRICT: "1" },
        timeoutMs: 30_000,
      });
      expect(result.code).toBe(1);
      expect(result.stderr).toContain("FX_PROVIDER_ORDER accepts comma-separated provider slugs (letters, digits, '-'), at most 8, with no repeats");
      expect(result.stdout).not.toContain("MAIN_ANSWER_OK");
      expect(gateway.requests).toEqual([]);
      expect(gateway.titleRequests).toEqual([]);
    } finally {
      gateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, 60_000);
}

// A mistyped FX_PERMISSION_MODE must not fall back to the saved full access:
// the person asked for a mode, and fx cannot tell which one.
test("fx ask refuses a mistyped FX_PERMISSION_MODE before any request when full access is saved", async () => {
  const root = createFixtureRoot("refused-permission-mode", JSON.stringify({ permission_mode: "full-access", yolo_acknowledged: true }));
  const marker = join(root.workspace, "ran.txt");
  let calls = 0;
  const gateway = startDynamicFakeGateway(() => {
    calls += 1;
    if (calls === 1) return fakeShellRun("typo_mode_1", `printf ran > ${JSON.stringify(marker)}`);
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
  });
  try {
    const result = await runFx(["ask", "write the marker file"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_PERMISSION_MODE: "ful-access" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("FX_PERMISSION_MODE accepts ask, auto, or full-access");
    expect(result.stdout).not.toContain("MAIN_ANSWER_OK");
    expect(existsSync(marker)).toBe(false);
    expect(gateway.requests).toEqual([]);
    expect(gateway.classifierRequests).toEqual([]);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

// AI Gateway refuses a request that none of the listed providers can serve.
// A review it refuses gives no decision, and fx ask holds the action.
test("fx ask holds an action whose safety review AI Gateway refuses under provider_strict", async () => {
  const root = createFixtureRoot("routing-refused", JSON.stringify({ provider_order: ["azure"], provider_strict: true }));
  const marker = join(root.workspace, "refused.txt");
  const message = "No provider in the allowed list serves this model.";
  let calls = 0;
  const gateway = startDynamicFakeGateway(async () => {
    calls += 1;
    if (calls === 1) return fakeShellRun("strict_refused_1", `printf refused > ${JSON.stringify(marker)}`);
    return fakeGatewayFinalText("HELD_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    classifierResponses: [new Response(
      JSON.stringify({ error: { message, type: "no_providers_available", param: { name: "RestrictedProvidersError", message } } }),
      { status: 403, headers: { "content-type": "application/json" } },
    )],
  });
  try {
    const result = await runFx(["ask", "write the refused marker file"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_PERMISSION_MODE: "auto", FX_MAX_AGENT_STEPS: "4" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("HELD_ANSWER_OK");
    expect(existsSync(marker)).toBe(false);
    expect(gateway.classifierRequests.map((request) => gatewayRouting(request.body))).toEqual([{ order: undefined, only: ["azure"] }]);
    // The agent reads that the review gave no decision and the action is
    // held, not a pass.
    expect(gateway.requests).toHaveLength(2);
    expect(gateway.requests[1]!.body).toContain("Safety reviewer unavailable; action held");
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test("fx ask keeps the derived title when session_titles is off", async () => {
  const root = createFixtureRoot("disabled", JSON.stringify({ session_titles: false }));
  const gateway = startTitleAwareGateway();
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(titleRequests(gateway).length).toBe(0);
    // A torn first line would hide the session from rootSessionIds, so the derived title must be there.
    const titles = sessionTitles(root, endedLogLines);
    expect(titles).toHaveLength(1);
    expect(titles[0]).toContain("refactor the renderer loop");
    expect(titles).not.toContain(GENERATED_TITLE);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test("fx ask keeps the derived title when the title model output is unusable", async () => {
  const root = createFixtureRoot("unusable");
  const tracePath = join(root.root, "trace.log");
  let titleSent = false;
  const gateway = startDynamicFakeGateway(async () => {
    await waitUntil(
      () => titleSent && traceHas(tracePath, "event=title_generation_done status=unavailable"),
      "the unusable title task to finish before the main answer",
    );
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      titleSent = true;
      return fakeGatewayFinalText("\n  \n");
    }],
  });
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(traceHas(tracePath, "event=title_generation_done status=unavailable")).toBe(true);
    expect(traceHas(tracePath, "reason=exit_no_wait")).toBe(false);
    const titles = sessionTitles(root, endedLogLines);
    expect(titles.length).toBe(1);
    expect(titles[0]).toContain("refactor the renderer loop");
    expect(titles[0]).not.toBe(GENERATED_TITLE);
    expect(titles[0].length).toBeGreaterThan(0);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

function watchTraceFor(tracePath: string, needle: string): { ready: Promise<void>; close: () => void } {
  writeFileSync(tracePath, "");
  let watcher: ReturnType<typeof watch> | undefined;
  let poll: ReturnType<typeof setInterval> | undefined;
  let settled = false;
  let finish!: () => void;
  const stopTimers = () => {
    watcher?.close();
    watcher = undefined;
    if (poll !== undefined) {
      clearInterval(poll);
      poll = undefined;
    }
  };
  const close = () => {
    stopTimers();
    if (!settled) {
      settled = true;
      finish();
    }
  };
  const ready = new Promise<void>((resolve, reject) => {
    finish = resolve;
    const check = () => {
      if (settled) return;
      try {
        if (traceHas(tracePath, needle)) close();
      } catch (error) {
        stopTimers();
        settled = true;
        reject(error);
      }
    };
    watcher = watch(tracePath, check);
    watcher.on("error", (error) => {
      if (settled) return;
      stopTimers();
      settled = true;
      reject(error);
    });
    // Bun's fs.watch on Linux/macOS can coalesce or miss a fast append;
    // backstop the watcher with a short poll so traceWatch.ready never hangs.
    poll = setInterval(check, 25);
    poll.unref?.();
    check();
  });
  return { ready, close };
}

test("fx ask skips installing a generated title truncated by length finish reason", async () => {
  const root = createFixtureRoot("truncated-length");
  const tracePath = join(root.root, "trace.log");
  const traceWatch = watchTraceFor(tracePath, "event=title_generation_done");
  const truncatedTitle = "Truncated Titl";
  let markTitleSent!: () => void;
  const titleSent = new Promise<void>((resolve) => {
    markTitleSent = resolve;
  });
  const gateway = startDynamicFakeGateway(async () => {
    await titleSent;
    await traceWatch.ready;
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      markTitleSent();
      return fakeGatewaySse([
        { type: "text-delta", id: "title_1", delta: truncatedTitle },
        {
          type: "finish",
          finishReason: { unified: "length", raw: "length" },
          usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
        },
      ]);
    }],
  });
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(titleRequests(gateway)).toHaveLength(1);
    expect(traceHas(tracePath, "event=title_generation_done")).toBe(true);
    expect(traceHas(tracePath, "reason=exit_no_wait")).toBe(false);
    expect(traceHas(tracePath, "event=title_generation_apply result=installed")).toBe(false);

    const titles = sessionTitles(root, endedLogLines);
    expect(titles).toHaveLength(1);
    expect(titles[0]).toContain("refactor the renderer loop");
    expect(titles[0]).not.toContain(truncatedTitle);

    const list = await runFx(["sessions", "--json"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    expect(list.stdout).toContain("refactor the renderer loop");
    expect(list.stdout).not.toContain(truncatedTitle);
  } finally {
    traceWatch.close();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test("fx ask installs a generated title when finish reason is stop", async () => {
  const root = createFixtureRoot("finish-stop");
  const tracePath = join(root.root, "trace.log");
  const traceWatch = watchTraceFor(tracePath, "event=title_generation_done");
  const completeTitle = "Clean Complete Title";
  let markTitleSent!: () => void;
  const titleSent = new Promise<void>((resolve) => {
    markTitleSent = resolve;
  });
  const gateway = startDynamicFakeGateway(async () => {
    await titleSent;
    await traceWatch.ready;
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      markTitleSent();
      return fakeGatewaySse([
        { type: "text-delta", id: "title_1", delta: completeTitle },
        {
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
        },
      ]);
    }],
  });
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(titleRequests(gateway)).toHaveLength(1);
    expect(traceHas(tracePath, "event=title_generation_done")).toBe(true);
    expect(traceHas(tracePath, "reason=exit_no_wait")).toBe(false);
    expect(sessionTitles(root, endedLogLines)).toContain(completeTitle);

    const list = await runFx(["sessions", "--json"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    expect(list.stdout).toContain(completeTitle);
  } finally {
    traceWatch.close();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test("fx ask exits soon after its answer while the title request never answers", async () => {
  const root = createFixtureRoot("title-hang");
  const tracePath = join(root.root, "trace.log");
  let titleArrived = false;
  let markTitleArrived!: () => void;
  const titleArrivedPromise = new Promise<void>((resolve) => {
    markTitleArrived = () => {
      titleArrived = true;
      resolve();
    };
  });
  let answerReleasedAt = 0;
  const gateway = startDynamicFakeGateway(async () => {
    await titleArrivedPromise;
    answerReleasedAt = Date.now();
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      markTitleArrived();
      return new Promise<Response>(() => {});
    }],
  });
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    const elapsedMs = Date.now() - answerReleasedAt;
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(titleArrived).toBe(true);
    // fx ask cancels a pending title at exit with zero wait instead of holding
    // exit for the 2 s grace or 15 s deadline.
    expect(elapsedMs).toBeLessThan(1_000);
    expect(readFileSync(tracePath, "utf8")).toContain("event=title_generation_dropped reason=exit_no_wait");

    // The session keeps the title derived from its first prompt.
    const titles = sessionTitles(root, endedLogLines);
    expect(titles).toHaveLength(1);
    expect(titles[0]).toContain("refactor the renderer loop");
    const list = await runFx(["sessions", "--json"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    expect(list.stdout).toContain(titles[0]);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test("fx ask exits right after its answer when a title takes 3 s and fx sessions --json keeps the fallback title", async () => {
  const root = createFixtureRoot("title-slow-3s");
  const tracePath = join(root.root, "trace.log");
  let titleArrived = false;
  let markTitleArrived!: () => void;
  const titleArrivedPromise = new Promise<void>((resolve) => {
    markTitleArrived = () => {
      titleArrived = true;
      resolve();
    };
  });
  let slowTimer: ReturnType<typeof setTimeout> | undefined;
  let answerReleasedAt = 0;
  const gateway = startDynamicFakeGateway(async () => {
    await titleArrivedPromise;
    answerReleasedAt = Date.now();
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      markTitleArrived();
      return new Promise<Response>((resolve) => {
        slowTimer = setTimeout(() => resolve(fakeGatewayFinalText(GENERATED_TITLE)), 3_000);
      });
    }],
  });
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    const elapsedMs = Date.now() - answerReleasedAt;
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(titleArrived).toBe(true);
    expect(elapsedMs).toBeLessThan(1_000);
    expect(readFileSync(tracePath, "utf8")).toContain("event=title_generation_dropped reason=exit_no_wait");

    const list = await runFx(["sessions", "--json"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    const parsed = JSON.parse(list.stdout) as { sessions: Array<{ title: string }> };
    expect(parsed.sessions).toHaveLength(1);
    expect(parsed.sessions[0]!.title).toBe("refactor the renderer loop to fix the crash");
    expect(parsed.sessions[0]!.title).not.toBe(GENERATED_TITLE);
  } finally {
    if (slowTimer) clearTimeout(slowTimer);
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test("fx ask keeps a generated title that finishes before the answer without waiting at exit", async () => {
  const root = createFixtureRoot("title-fast-ready");
  const tracePath = join(root.root, "trace.log");
  const gateway = startDynamicFakeGateway(async () => {
    await waitUntil(() => traceHas(tracePath, "event=title_generation_done status=generated"), "the title task to finish before the main answer");
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => fakeGatewayFinalText(GENERATED_TITLE)],
  });
  try {
    const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(sessionTitles(root, endedLogLines)).toContain(GENERATED_TITLE);
    expect(readFileSync(tracePath, "utf8")).not.toContain("event=title_generation_dropped");

    const list = await runFx(["sessions", "--json"], {
      cwd: root.workspace,
      env: baseEnv(root, gateway),
      timeoutMs: 15_000,
    });
    expect(list.code).toBe(0);
    const parsed = JSON.parse(list.stdout) as { sessions: Array<{ title: string }> };
    expect(parsed.sessions).toHaveLength(1);
    expect(parsed.sessions[0]!.title).toBe(GENERATED_TITLE);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test("fx ask exits promptly on SIGINT while its title request never answers", async () => {
  const root = createFixtureRoot("interrupt");
  let chatArrived!: () => void;
  let titleArrived!: () => void;
  const chatRequest = new Promise<void>((resolve) => { chatArrived = resolve; });
  const titleRequest = new Promise<void>((resolve) => { titleArrived = resolve; });
  // Neither request ever gets response headers.
  const gateway = startDynamicFakeGateway(() => {
    chatArrived();
    return new Promise<Response>(() => {});
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [() => {
      titleArrived();
      return new Promise<Response>(() => {});
    }],
  });
  const child = bunSpawnFx(["ask", "refactor the renderer loop to fix the crash"], {
    cwd: root.workspace,
    env: baseEnv(root, gateway),
    stdout: "pipe",
    stderr: "pipe",
  });
  try {
    await Promise.all([chatRequest, titleRequest]);
    const signalledAt = Date.now();
    child.kill("SIGINT");
    // The title call's own deadline is 15 s, so an exit that waits for it
    // lands far past this bound.
    const code = await Promise.race([child.exited, Bun.sleep(8_000).then(() => null)]);
    expect(Date.now() - signalledAt).toBeLessThan(2_000);
    expect(code).toBe(130);
  } finally {
    if (child.exitCode === null) child.kill("SIGKILL");
    await child.exited;
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 30_000);

const SKIP_TMUX = !tmuxAvailable();

function traceTmpDir(root: FixtureRoot): string {
  const dir = join(root.root, "tmp");
  mkdirSync(dir, { recursive: true });
  return dir;
}

async function captureTraceReport(tui: TmuxSession, root: FixtureRoot): Promise<TraceReport> {
  // The whole file, and the notice that lets the next /trace start.
  return runTrace(tui, traceTmpDir(root));
}

test.skipIf(SKIP_TMUX)("tui trace report shows an installed session title", async () => {
  const root = createFixtureRoot("tui-trace", JSON.stringify({ status_line: { session: true } }));
  const gateway = startTitleAwareGateway();
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: { ...baseEnv(root, gateway), TMPDIR: traceTmpDir(root) },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText("refactor the renderer loop to fix the crash");
    await tui.waitForText("MAIN_ANSWER_OK", 20000);
    await tui.waitForText(GENERATED_TITLE, 15000);

    const report = await captureTraceReport(tui, root);
    const title = report.one("session_title");
    expect(title.setting).toBe(true);
    expect(title.title).toBe(GENERATED_TITLE);
    expect(title.generation).toMatchObject({ status: "installed", model: TITLE_MODEL });
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test.skipIf(SKIP_TMUX)("tui trace report explains why no session title was generated", async () => {
  const root = createFixtureRoot("tui-trace-failed");
  const gateway = startDynamicFakeGateway(_raw => fakeGatewayFinalText("MAIN_ANSWER_OK"), {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [fakeGatewayFinalText("\n  \n")],
  });
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: { ...baseEnv(root, gateway), TMPDIR: traceTmpDir(root) },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText("refactor the renderer loop to fix the crash");
    await tui.waitForText("MAIN_ANSWER_OK", 20000);

    // The title task finishes right after the fake gateway responds, but there
    // is no visible signal for a failed title, so retry while it is running.
    const deadline = Date.now() + 20_000;
    let generation: unknown;
    while (Date.now() < deadline) {
      const report = await captureTraceReport(tui, root);
      generation = report.one("session_title").generation;
      if ((generation as { status?: string }).status !== "running") break;
      await new Promise(resolve => setTimeout(resolve, 250));
    }
    expect(generation).toMatchObject({ status: "failed", model: "openai/gpt-5.6-luna", reason: "unsanitizable" });
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test.skipIf(SKIP_TMUX)("tui shows the generated session title", async () => {
  const root = createFixtureRoot("tui", JSON.stringify({ status_line: { session: true } }));
  const gateway = startTitleAwareGateway();
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: baseEnv(root, gateway),
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText("refactor the renderer loop to fix the crash");
    await tui.waitForText("MAIN_ANSWER_OK", 20000);
    await tui.waitForText(GENERATED_TITLE, 15000);
    expect(sessionTitles(root)).toContain(GENERATED_TITLE);
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test.skipIf(SKIP_TMUX)("tui generates a title in the fresh session an upgrade relaunch opens for a session that saved nothing", async () => {
  const root = createFixtureRoot("tui-upgrade-title", JSON.stringify({ status_line: { session: true } }));
  const installDir = join(root.root, "install");
  mkdirSync(installDir);
  const installedFx = join(installDir, "fx");
  copyFileSync(FX_BIN, installedFx);
  chmodSync(installedFx, 0o755);
  const argvLogPath = join(root.root, "upgrade-argv.log");
  const release = startUpgradeServer(root.root, argvLogPath);
  const gateway = startTitleAwareGateway();
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(installedFx),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: {
        ...baseEnv(root, gateway),
        FX_AUTO_UPGRADE: "1",
        FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
        FX_TEST_UPGRADE_IDLE_QUIET_MS: "3600000",
      },
    });
    await tui.waitForStableComposer(15000);
    // No prompt before the relaunch: the session stays pristine and untitled.
    await tui.waitForText("Update ready: ctrl+g to reload", 60_000);
    await tui.sendHexBytes(["07"]);
    await tui.waitForStableComposer(15000);

    // The relaunch hands over the session, which saved nothing without a
    // turn (D2), so the new build opens a fresh session with the update's
    // notice instead (D81).
    const handed = readFileSync(argvLogPath, "utf8").trim().split("\n")
      .map(line => line.split("\t"))
      .find(args => args[0] === installedFx && args[1] === "resume" && args[3] === "--upgrade-relaunch");
    expect(handed).toBeDefined();
    await tui.waitForText("fx has been updated to ", 15000);

    await tui.sendText("refactor the renderer loop to fix the crash");
    await tui.waitForText("MAIN_ANSWER_OK", 20000);
    await tui.waitForText(GENERATED_TITLE, 15000);
    expect(sessionTitles(root)).toContain(GENERATED_TITLE);
    expect(rootSessionIds(root.home)).not.toContain(handed![2]);
    expect(titleRequests(gateway).length).toBe(1);
  } finally {
    await tui?.kill();
    gateway.stop();
    release.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 120_000);

// A bare /rename asks the title model again, from the chat's newest
// messages, and saves its answer as the person's own title.

const SLACK_LINK = "https://example.slack.com/archives/C0123/p1796941198307639";
const RENAMED_TITLE = "Flaky resize test fix";

function startRenameGateway(titleResponses: FakeGatewayTitleResponse[]) {
  let turn = 0;
  return startDynamicFakeGateway(() => fakeGatewayFinalText(`MAIN_ANSWER_${++turn}`), {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses,
  });
}

async function startRenameTui(root: FixtureRoot, gateway: ReturnType<typeof startRenameGateway>): Promise<TmuxSession> {
  const tui = await TmuxSession.create({
    cmd: JSON.stringify(FX_BIN),
    cwd: root.workspace,
    isolated: true,
    remainOnExit: true,
    stderrPath: join(root.root, "stderr.log"),
    env: baseEnv(root, gateway),
  });
  await tui.waitForStableComposer(15000);
  return tui;
}

test.skipIf(SKIP_TMUX)("tui /rename with no title names the session again from its recent messages", async () => {
  const root = createFixtureRoot("tui-rename-again", JSON.stringify({ status_line: { session: true } }));
  const gateway = startRenameGateway([fakeGatewayFinalText("Slack thread"), fakeGatewayFinalText(RENAMED_TITLE)]);
  let tui: TmuxSession | undefined;
  try {
    tui = await startRenameTui(root, gateway);
    await tui.sendText(SLACK_LINK);
    await tui.waitForText("MAIN_ANSWER_1", 20000);
    await tui.waitForText("Slack thread", 15000);
    await tui.waitForPane(turnSettled, 15000);
    await tui.sendText("now fix the flaky resize test");
    await tui.waitForText("MAIN_ANSWER_2", 20000);
    await tui.waitForPane(turnSettled, 15000);

    await tui.sendText("/rename");
    await tui.waitForText(`renamed to "${RENAMED_TITLE}"`, 15000);
    expect(titleRequests(gateway)).toHaveLength(2);
    const request = titleRequests(gateway)[1]!;
    expect(request.headers.get("ai-language-model-id")).toBe(TITLE_MODEL);
    expect(request.body).toContain("from its most recent messages");
    expect(request.body).toContain(SLACK_LINK);
    expect(request.body).toContain("now fix the flaky resize test");
    expect(request.body).toContain("MAIN_ANSWER_2");
    expect(lastTitle(root)).toBe(RENAMED_TITLE);
    expect(gateway.requests).toHaveLength(2);

    const list = await runFx(["sessions", "--json"], { cwd: root.workspace, env: baseEnv(root, gateway), timeoutMs: 15_000 });
    expect(list.code).toBe(0);
    expect(list.stdout).toContain(RENAMED_TITLE);
    expect(readFileSync(join(root.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 90_000);

const TITLE_IDENTITY_SENTENCE = 'The user is talking to fx, a coding agent; "you" in the message means fx.';

function titleSystemInstruction(body: string): string {
  const prompt = (JSON.parse(body).prompt ?? []) as Array<{ role?: string; content?: unknown }>;
  return prompt
    .filter((message) => message.role === "system")
    .map((message) => {
      if (typeof message.content === "string") return message.content;
      if (Array.isArray(message.content)) {
        return message.content
          .map((part) => (part && typeof part === "object" && "text" in part ? String((part as { text: unknown }).text) : ""))
          .join("");
      }
      return "";
    })
    .join("\n");
}

test("fx ask tells the title model that you means fx while keeping the request prefix", async () => {
  const root = createFixtureRoot("ask-identity");
  const tracePath = join(root.home, "trace.log");
  const gateway = startTitleAwareGateway(tracePath);
  try {
    const prompt = "how to give you access to ntoion?";
    const result = await runFx(["ask", prompt], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code, `trace: ${tracePath}\nstderr: ${result.stderr}`).toBe(0);
    const titleCalls = titleRequests(gateway);
    expect(titleCalls, `trace: ${tracePath}`).toHaveLength(1);
    const system = titleSystemInstruction(titleCalls[0]!.body);
    expect(system.startsWith(TITLE_GENERATION_MARKER), `trace: ${tracePath}\nsystem: ${system}`).toBe(true);
    expect(system, `trace: ${tracePath}`).toContain(TITLE_IDENTITY_SENTENCE);
    expect(titleCalls[0]!.body, `trace: ${tracePath}`).toContain(prompt);
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test.skipIf(SKIP_TMUX)("tui /rename tells the title model that you means fx while keeping the request prefix", async () => {
  const root = createFixtureRoot("tui-rename-identity", JSON.stringify({ status_line: { session: true } }));
  const tracePath = join(root.home, "trace.log");
  const gateway = startRenameGateway([fakeGatewayFinalText("Initial title"), fakeGatewayFinalText("Give fx Notion access")]);
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      stderrPath: join(root.root, "stderr.log"),
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText("how to give you access to ntoion?");
    await tui.waitForText("MAIN_ANSWER_1", 20000);
    await tui.waitForText("Initial title", 15000);
    await tui.waitForPane(turnSettled, 15000);

    await tui.sendText("/rename");
    await tui.waitForText('renamed to "Give fx Notion access"', 15000);
    expect(titleRequests(gateway), `trace: ${tracePath}`).toHaveLength(2);
    const system = titleSystemInstruction(titleRequests(gateway)[1]!.body);
    expect(system.startsWith(TITLE_GENERATION_MARKER), `trace: ${tracePath}\nsystem: ${system}`).toBe(true);
    expect(system, `trace: ${tracePath}`).toContain("from its most recent messages");
    expect(system, `trace: ${tracePath}`).toContain(TITLE_IDENTITY_SENTENCE);
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 90_000);

test.skipIf(SKIP_TMUX)("tui /rename with no title keeps the old title and says why when it cannot name the chat", async () => {
  const root = createFixtureRoot("tui-rename-kept");
  const gateway = startRenameGateway([fakeGatewayTitleDefault(), new Response("forbidden", { status: 403 })]);
  let tui: TmuxSession | undefined;
  try {
    tui = await startRenameTui(root, gateway);
    // A chat with no message yet has nothing to name.
    await tui.sendText("/rename");
    await tui.waitForText("nothing to name yet: send a message first", 10000);
    expect(titleRequests(gateway)).toHaveLength(0);

    await tui.sendText(FIRST_PROMPT);
    await tui.waitForText("MAIN_ANSWER_1", 20000);
    await tui.waitForPane(turnSettled, 15000);
    await waitUntil(() => titleRequests(gateway).length === 1, "the first title request");

    await tui.sendText("/rename");
    await tui.waitForText("the title model refused the request (forbidden)", 15000);
    expect(await tui.capturePane()).toContain(`kept "${FIRST_PROMPT}"`);
    expect(titleRequests(gateway)).toHaveLength(2);
    expect(lastTitle(root)).toBe(FIRST_PROMPT);
    expect(readFileSync(join(root.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 90_000);

test.skipIf(SKIP_TMUX)("tui /rename with no title ends with its session, and its answer never reaches the next one", async () => {
  const root = createFixtureRoot("tui-rename-session-switch");
  const tracePath = join(root.root, "trace.log");
  let releaseHeld!: () => void;
  const held = new Promise<void>((resolve) => { releaseHeld = resolve; });
  const gateway = startRenameGateway([fakeGatewayTitleDefault(), async () => {
    await held;
    return new Response("forbidden", { status: 403 });
  }]);
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      stderrPath: join(root.root, "stderr.log"),
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText(FIRST_PROMPT);
    await tui.waitForText("MAIN_ANSWER_1", 20000);
    await tui.waitForPane(turnSettled, 15000);
    await waitUntil(() => titleRequests(gateway).length === 1, "the first title request");

    await tui.sendText("/rename");
    await tui.waitForText("naming the session from its recent messages", 10000);
    await waitUntil(() => titleRequests(gateway).length === 2, "the held /rename request");

    await tui.sendText("/new");
    await waitUntil(() => traceHas(tracePath, "event=title_rename_dropped reason=session_closed"), "the /rename request to end with its session");
    releaseHeld();
    // The new session asks for its own title; the old request does not hold it.
    await tui.sendText("/rename");
    await tui.waitForText("nothing to name yet: send a message first", 10000);
    const pane = await tui.captureFullScrollback();
    expect(pane).not.toContain("already naming the session");
    expect(pane).not.toContain("the title model refused the request");
    expect(readFileSync(join(root.root, "stderr.log"), "utf8")).toBe("");
  } finally {
    releaseHeld();
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 90_000);

// Title requests made with a refreshable sign-in. Another fx process can
// refresh the shared fx login after this one has read it, so the token it holds
// in memory is rejected while the store already holds a newer one. The title
// request sends the stored token, and after a 401 sends once more only with a
// stored token that replaced the rejected one. It never refreshes the login
// itself (tests/tla/session_title/SessionTitle.tla BackgroundNeverRefreshes).

const FIRST_PROMPT = "refactor the renderer loop to fix the crash";

function loginEnv(root: FixtureRoot, gateway: { baseUrl: string; chatUrl: string }, issuer: { issuerUrl: string }) {
  return {
    ...baseEnv(root, gateway),
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
    FX_OAUTH_CLIENT_ID: "test-client",
    FX_NO_OPEN_BROWSER: "1",
  };
}

/// A title channel that answers with the generated title only for `accepts`.
function titleFor(accepts: (token: string) => boolean) {
  return (_body: string, headers: Headers) =>
    accepts(bearer(headers)) ? fakeGatewayFinalText(GENERATED_TITLE) : unauthorized();
}

function titleTokens(gateway: ReturnType<typeof startDynamicFakeGateway>): string[] {
  return gateway.titleRequests.map((request) => bearer(request.headers));
}

function lastTitle(root: FixtureRoot, read: typeof logLines = logLines): string | undefined {
  return sessionTitles(root, read).at(-1);
}

function startLoginGateway(titles: Array<(body: string, headers: Headers) => Response>, waitForTracePath?: string) {
  return startDynamicFakeGateway(async () => {
    if (waitForTracePath) {
      await waitUntil(() => traceHas(waitForTracePath, "event=title_generation_done"), "the title task to finish before the main answer");
    }
    return fakeGatewayFinalText("MAIN_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: titles,
  });
}

async function askWithLogin(label: string, titles: (home: string) => Array<(body: string, headers: Headers) => Response>) {
  const root = createFixtureRoot(label);
  const tracePath = join(root.root, "trace.log");
  const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
  writeFxLogin(root.home, issuer.issuerUrl, "launch-token");
  const gateway = startLoginGateway(titles(root.home), tracePath);
  try {
    const result = await runFx(["ask", FIRST_PROMPT], {
      cwd: root.workspace,
      env: { ...loginEnv(root, gateway, issuer), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    // A title request never refreshes the login all fx processes share.
    expect(issuer.refreshes).toHaveLength(0);
    return { tokens: titleTokens(gateway), title: lastTitle(root, endedLogLines), stored: storedFxLoginToken(root.home) };
  } finally {
    gateway.stop();
    issuer.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}

test("fx ask keeps the derived title without refreshing the login when the gateway rejects the stored one", async () => {
  const rejected = titleFor(() => false);
  const run = await askWithLogin("login-401-stored", () => [rejected, rejected]);
  expect(run.tokens).toEqual(["launch-token"]);
  expect(run.stored).toBe("launch-token");
  expect(run.title).toContain("refactor the renderer loop");
}, 45_000);

test("fx ask sends a rejected title with the login another fx already renewed, without refreshing", async () => {
  const accept = titleFor((token) => token === "other-fx-token");
  // The first title request arrives after another fx renewed the login.
  const run = await askWithLogin("login-401-renewed-elsewhere", (home) => [(body, headers) => {
    rotateFxLogin(home, "other-fx-token");
    return accept(body, headers);
  }, accept, accept]);
  expect(run.tokens).toEqual(["launch-token", "other-fx-token"]);
  expect(run.title).toBe(GENERATED_TITLE);
}, 45_000);

test("fx ask sends the title at most twice while another fx keeps renewing the login", async () => {
  let renewals = 0;
  const run = await askWithLogin("login-401-always", (home) => Array.from({ length: 3 }, () => () => {
    renewals += 1;
    rotateFxLogin(home, `other-fx-token-${renewals}`);
    return unauthorized();
  }));
  expect(run.tokens).toEqual(["launch-token", "other-fx-token-1"]);
  expect(run.title).toContain("refactor the renderer loop");
}, 45_000);

test("fx ask never sends the title with the login another fx signed in to another team", async () => {
  const any = titleFor(() => true);
  const run = await askWithLogin("login-other-team", (home) => [() => {
    signInFxLoginToTeam(home, "other-team-token", "team_other");
    return unauthorized();
  }, any, any]);
  expect(run.tokens).toEqual(["launch-token"]);
  expect(run.stored).toBe("other-team-token");
  expect(run.title).toContain("refactor the renderer loop");
}, 45_000);

function seedSameTeamAccount(
  home: string,
  issuer: string,
  accessToken: string,
  accountId: string,
): string {
  return signInKeyedFxLogin(home, {
    issuer,
    client_id: "test-client",
    access_token: accessToken,
    refresh_token: `${accessToken}-refresh`,
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    team_id: "team_shared",
    team_slug: "team-shared-slug",
    account_id: accountId,
  });
}

function replaceSameTeamAccount(
  home: string,
  issuer: string,
  previousKey: string,
  accessToken: string,
  accountId: string,
): void {
  seedSameTeamAccount(home, issuer, accessToken, accountId);
  signOutKeyedFxLogin(home, previousKey);
}

function sameTeamLoginEnv(
  root: FixtureRoot,
  gateway: { baseUrl: string; chatUrl: string },
  issuer: { issuerUrl: string },
  tracePath: string,
) {
  return {
    ...loginEnv(root, gateway, issuer),
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "session",
  };
}

test("fx ask never sends the title with another account's login on the same team after switching before send", async () => {
  const fixture = createIsolatedReasoningFixture();
  const root: FixtureRoot = { root: fixture.home, home: fixture.home, workspace: fixture.workspace };
  const tracePath = join(fixture.home, "trace.log");
  const modelsArrived = createDeferred<void>();
  const releaseModels = createDeferred<void>();
  const titleArrived = createDeferred<CapturedGatewayCall>();
  const payload = buildReasoningModelsPayload([
    { id: MAIN_MODEL, efforts: ["medium", "high"] },
    { id: TITLE_MODEL, efforts: ["high", "medium", "low", "none"] },
  ]);
  let issuer: ReturnType<typeof startFakeIssuer> | undefined;
  let gateway: ReturnType<typeof startReasoningGateway> | undefined;
  try {
    issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    const issuerUrl = issuer.issuerUrl;
    seedSameTeamAccount(fixture.home, issuerUrl, "tok-acct-a", "acct_a");
    gateway = startReasoningGateway();
    let titlesBeforeRelease = 0;
    const record = gateway.reset({
      modelsResponse: async () => {
        modelsArrived.resolve();
        await releaseModels.promise;
        return Response.json(payload);
      },
      onTitle: (call) => {
        titleArrived.resolve(call);
        return fakeGatewayFinalText(GENERATED_TITLE);
      },
      onMain: async () => {
        await waitUntil(
          () => traceHas(tracePath, "event=title_generation_done"),
          "the title task to finish before the main answer",
        );
        return fakeGatewayFinalText("MAIN_ANSWER_OK");
      },
    });
    const askPromise = runFx(["ask", FIRST_PROMPT], {
      cwd: fixture.workspace,
      env: sameTeamLoginEnv(root, gateway, issuer, tracePath),
      timeoutMs: 30_000,
    });
    let earlyExit: Awaited<typeof askPromise> | undefined;
    try {
      const gate = await Promise.race([
        modelsArrived.promise.then(() => "models" as const),
        askPromise.then((early) => ({ early })),
      ]);
      if (gate !== "models") {
        earlyExit = gate.early;
      } else {
        titlesBeforeRelease = record.titleCalls.length;
        // Keep account A signed in alongside B; adding B must not steer this process to B.
        seedSameTeamAccount(fixture.home, issuerUrl, "tok-acct-b", "acct_b");
      }
    } finally {
      releaseModels.resolve();
    }
    const result = earlyExit ?? await askPromise;
    expect(
      earlyExit,
      earlyExit ? `fx ask exited before requesting /models (code=${earlyExit.code}): ${earlyExit.stderr}` : undefined,
    ).toBeUndefined();
    expect(result.timedOut).toBe(false);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(record.unexpected).toEqual([]);
    expect(titlesBeforeRelease).toBe(0);
    const titleCall = await waitWithTimeout(titleArrived.promise, 500);
    expect(titleCall, "title request missing").toBeDefined();
    expect(record.titleCalls).toHaveLength(1);
    expectModelsBefore(record, 200, titleCall!.seq, "pre-send switch title");
    expect(record.titleCalls.map((call) => call.authorization)).toEqual(["Bearer tok-acct-a"]);
    expect(titleCall!.model).toBe(TITLE_MODEL);
    expect(titleCall!.body.reasoning).toBe("none");
    expect(issuer.refreshes).toHaveLength(0);
    expect(storedFxLoginToken(fixture.home)).toBe("tok-acct-b");
    expect(lastTitle(root, endedLogLines)).toBe(GENERATED_TITLE);
  } finally {
    releaseModels.resolve();
    gateway?.stop();
    issuer?.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
}, 45_000);

test("fx ask never sends the title with another account's login on the same team after a 401", async () => {
  const fixture = createIsolatedReasoningFixture();
  const root: FixtureRoot = { root: fixture.home, home: fixture.home, workspace: fixture.workspace };
  const tracePath = join(fixture.home, "trace.log");
  const payload = buildReasoningModelsPayload([
    { id: MAIN_MODEL, efforts: ["medium", "high"] },
    { id: TITLE_MODEL, efforts: ["high", "medium", "low", "none"] },
  ]);
  let issuer: ReturnType<typeof startFakeIssuer> | undefined;
  let gateway: ReturnType<typeof startReasoningGateway> | undefined;
  try {
    issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    const issuerUrl = issuer.issuerUrl;
    seedSameTeamAccount(fixture.home, issuerUrl, "tok-acct-a", "acct_a");
    gateway = startReasoningGateway();
    let titleAttempts = 0;
    const record = gateway.reset({
      modelsResponse: () => Response.json(payload),
      onTitle: () => {
        titleAttempts += 1;
        if (titleAttempts === 1) {
          // Keep account A signed in alongside B; adding B must not steer retries to B.
          seedSameTeamAccount(fixture.home, issuerUrl, "tok-acct-b", "acct_b");
          return unauthorized();
        }
        return fakeGatewayFinalText(GENERATED_TITLE);
      },
      onMain: async () => {
        await waitUntil(
          () => traceHas(tracePath, "event=title_generation_done"),
          "the title task to finish before the main answer",
        );
        return fakeGatewayFinalText("MAIN_ANSWER_OK");
      },
    });
    const result = await runFx(["ask", FIRST_PROMPT], {
      cwd: fixture.workspace,
      env: sameTeamLoginEnv(root, gateway, issuer, tracePath),
      timeoutMs: 30_000,
    });
    expect(result.timedOut).toBe(false);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain("MAIN_ANSWER_OK");
    expect(record.unexpected).toEqual([]);
    expect(record.titleCalls).toHaveLength(1);
    expect(record.titleCalls.map((call) => call.authorization)).toEqual(["Bearer tok-acct-a"]);
    expect(issuer.refreshes).toHaveLength(0);
    expect(storedFxLoginToken(fixture.home)).toBe("tok-acct-b");
    expect(lastTitle(root, endedLogLines)).toContain("refactor the renderer loop");
  } finally {
    gateway?.stop();
    issuer?.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
}, 45_000);

test("fx ask refuses to send when account A is deleted on the same team before send", async () => {
  const fixture = createIsolatedReasoningFixture();
  const root: FixtureRoot = { root: fixture.home, home: fixture.home, workspace: fixture.workspace };
  const tracePath = join(fixture.home, "trace.log");
  const modelsArrived = createDeferred<void>();
  const releaseModels = createDeferred<void>();
  const payload = buildReasoningModelsPayload([
    { id: MAIN_MODEL, efforts: ["medium", "high"] },
    { id: TITLE_MODEL, efforts: ["high", "medium", "low", "none"] },
  ]);
  let issuer: ReturnType<typeof startFakeIssuer> | undefined;
  let gateway: ReturnType<typeof startReasoningGateway> | undefined;
  try {
    issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    const issuerUrl = issuer.issuerUrl;
    const accountAKey = seedSameTeamAccount(fixture.home, issuerUrl, "tok-acct-a", "acct_a");
    gateway = startReasoningGateway();
    const record = gateway.reset({
      modelsResponse: async () => {
        modelsArrived.resolve();
        await releaseModels.promise;
        return Response.json(payload);
      },
      onTitle: () => fakeGatewayFinalText(GENERATED_TITLE),
      onMain: () => fakeGatewayFinalText("MAIN_ANSWER_OK"),
    });
    const askPromise = runFx(["ask", FIRST_PROMPT], {
      cwd: fixture.workspace,
      env: { ...sameTeamLoginEnv(root, gateway, issuer, tracePath), FX_TRACE_SCOPES: "session,auth,gateway" },
      timeoutMs: 30_000,
    });
    let earlyExit: Awaited<typeof askPromise> | undefined;
    try {
      const gate = await Promise.race([
        modelsArrived.promise.then(() => "models" as const),
        askPromise.then((early) => ({ early })),
      ]);
      if (gate !== "models") {
        earlyExit = gate.early;
      } else {
        replaceSameTeamAccount(fixture.home, issuerUrl, accountAKey, "tok-acct-b", "acct_b");
      }
    } finally {
      releaseModels.resolve();
    }
    const result = earlyExit ?? await askPromise;
    expect(
      earlyExit,
      earlyExit ? `fx ask exited before requesting /models (code=${earlyExit.code}): ${earlyExit.stderr}` : undefined,
    ).toBeUndefined();
    const diag = `trace=${tracePath} code=${result.code} stderr=${result.stderr} main=${JSON.stringify(record.mainCalls.map((c) => c.authorization))} title=${JSON.stringify(record.titleCalls.map((c) => c.authorization))}`;
    expect(result.timedOut, diag).toBe(false);
    expect(result.code, diag).not.toBe(0);
    expect(result.stderr, diag).toContain("credential refresh unavailable");
    expect(record.unexpected, diag).toEqual([]);
    expect(record.mainCalls, diag).toHaveLength(0);
    expect(record.titleCalls, diag).toHaveLength(0);
    expect(issuer.refreshes, diag).toHaveLength(0);
    expect(storedFxLoginToken(fixture.home), diag).toBe("tok-acct-b");
  } finally {
    releaseModels.resolve();
    gateway?.stop();
    issuer?.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
}, 45_000);

test("fx ask refuses subsequent sends when account A is deleted on the same team after a 401", async () => {
  const fixture = createIsolatedReasoningFixture();
  const root: FixtureRoot = { root: fixture.home, home: fixture.home, workspace: fixture.workspace };
  const tracePath = join(fixture.home, "trace.log");
  const payload = buildReasoningModelsPayload([
    { id: MAIN_MODEL, efforts: ["medium", "high"] },
    { id: TITLE_MODEL, efforts: ["high", "medium", "low", "none"] },
  ]);
  let issuer: ReturnType<typeof startFakeIssuer> | undefined;
  let gateway: ReturnType<typeof startReasoningGateway> | undefined;
  try {
    issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    const issuerUrl = issuer.issuerUrl;
    const accountAKey = seedSameTeamAccount(fixture.home, issuerUrl, "tok-acct-a", "acct_a");
    gateway = startReasoningGateway();
    let titleAttempts = 0;
    let deleted = false;
    const record = gateway.reset({
      modelsResponse: () => Response.json(payload),
      onTitle: () => {
        titleAttempts += 1;
        if (titleAttempts === 1) {
          replaceSameTeamAccount(fixture.home, issuerUrl, accountAKey, "tok-acct-b", "acct_b");
          deleted = true;
          return unauthorized();
        }
        return fakeGatewayFinalText(GENERATED_TITLE);
      },
      onMain: async (_call, mainIndex) => {
        await waitUntil(
          () => traceHas(tracePath, "event=title_generation_done"),
          "the title task to finish before the main answer",
        );
        // Step 1's preflight runs concurrently with the title thread; if it passed just before
        // onTitle #1 deleted A (even if its HTTP bytes arrive after), emit a tool call so step 2
        // runs preflight strictly after the deletion and fails deterministically.
        return mainIndex === 0
          ? fakeShellRun("c_after_401", "true", { profile: "clean" })
          : fakeGatewayFinalText("MAIN_ANSWER_OK");
      },
    });
    const result = await runFx(["ask", FIRST_PROMPT], {
      cwd: fixture.workspace,
      env: { ...sameTeamLoginEnv(root, gateway, issuer, tracePath), FX_TRACE_SCOPES: "session,auth,gateway" },
      timeoutMs: 30_000,
    });
    const diag = `trace=${tracePath} code=${result.code} stderr=${result.stderr} main=${JSON.stringify(record.mainCalls.map((c) => ({ seq: c.seq, auth: c.authorization })))} title=${JSON.stringify(record.titleCalls.map((c) => ({ seq: c.seq, auth: c.authorization })))}`;
    expect(result.timedOut, diag).toBe(false);
    expect(deleted, diag).toBe(true);
    expect(result.code, diag).not.toBe(0);
    expect(result.stderr, diag).toContain("credential refresh unavailable");
    expect(traceHas(tracePath, "outcome=refused_unavailable"), diag).toBe(true);
    expect(record.unexpected, diag).toEqual([]);
    expect(record.titleCalls, diag).toHaveLength(1);
    expect(record.titleCalls.map((c) => c.authorization), diag).toEqual(["Bearer tok-acct-a"]);
    expect(record.mainCalls.length, diag).toBeLessThanOrEqual(1);
    expect(record.mainCalls.every((c) => c.authorization === "Bearer tok-acct-a"), diag).toBe(true);
    expect(issuer.refreshes, diag).toHaveLength(0);
    expect(storedFxLoginToken(fixture.home), diag).toBe("tok-acct-b");
  } finally {
    gateway?.stop();
    issuer?.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
}, 45_000);

test("fx ask does not send the title again when the gateway refuses it with 403", async () => {
  const forbidden = () => Response.json({ error: { message: "Model not allowed", type: "permission_error" } }, { status: 403 });
  const run = await askWithLogin("login-403", (home) => [() => {
    rotateFxLogin(home, "other-fx-token");
    return forbidden();
  }, forbidden]);
  expect(run.tokens).toEqual(["launch-token"]);
  expect(run.title).toContain("refactor the renderer loop");
}, 45_000);

test("fx ask sends a static key's rejected title once", async () => {
  const root = createFixtureRoot("static-key-401");
  const tracePath = join(root.root, "trace.log");
  const rejected = titleFor(() => false);
  const gateway = startLoginGateway([rejected, rejected], tracePath);
  try {
    const result = await runFx(["ask", FIRST_PROMPT], {
      cwd: root.workspace,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
      timeoutMs: 30_000,
    });
    expect(result.code, result.stderr).toBe(0);
    expect(titleTokens(gateway)).toEqual(["synthetic-title"]);
    expect(lastTitle(root, endedLogLines)).toContain("refactor the renderer loop");
  } finally {
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 45_000);

test.skipIf(SKIP_TMUX)("tui sends the title with the login another fx refreshed after launch", async () => {
  const root = createFixtureRoot("tui-stale-login", JSON.stringify({ status_line: { session: true } }));
  const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
  writeFxLogin(root.home, issuer.issuerUrl, "launch-token");
  let accepted = "launch-token";
  const title = titleFor((token) => token === accepted);
  const gateway = startLoginGateway([title, title]);
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: loginEnv(root, gateway, issuer),
    });
    await tui.waitForStableComposer(15000);
    // Another fx refreshes the shared login, and the old token stops working.
    rotateFxLogin(root.home, "other-fx-token");
    accepted = "other-fx-token";
    await tui.sendText(FIRST_PROMPT);
    await tui.waitForText("MAIN_ANSWER_OK", 20000);
    await tui.waitForText(GENERATED_TITLE, 15000);
    expect(titleTokens(gateway)).toEqual(["other-fx-token"]);
    expect(issuer.refreshes).toHaveLength(0);
    expect(lastTitle(root)).toBe(GENERATED_TITLE);
  } finally {
    await tui?.kill();
    gateway.stop();
    issuer.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test.skipIf(SKIP_TMUX)("tui gets a title when the login is due for refresh at the first prompt", async () => {
  const root = createFixtureRoot("tui-due-login", JSON.stringify({ status_line: { session: true } }));
  const issuer = startFakeIssuer({ refresh: () => "renewed-token" });
  // Not expired, but past its refresh deadline: the prompt renews it first.
  writeFxLogin(root.home, issuer.issuerUrl, "launch-token", { expiresAtMs: Date.now() + 60_000 });
  const title = titleFor((token) => token === "renewed-token");
  const gateway = startLoginGateway([title, title]);
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: loginEnv(root, gateway, issuer),
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText(FIRST_PROMPT);
    await tui.waitForText("MAIN_ANSWER_OK", 20000);
    await tui.waitForText(GENERATED_TITLE, 15000);
    expect(titleTokens(gateway)).toEqual(["renewed-token"]);
    expect(issuer.refreshes).toHaveLength(1);
    expect(lastTitle(root)).toBe(GENERATED_TITLE);
  } finally {
    await tui?.kill();
    gateway.stop();
    issuer.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

type Held = { started: boolean; cancelled: boolean };

/// A tool-free reply that keeps streaming until fx cancels it.
function heldReply(held: Held): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  return new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      held.started = true;
      controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "held", delta: "Working on it.\n" })}\n\n`));
      timer = setInterval(() => controller.enqueue(encoder.encode(": held\n\n")), 50);
    },
    cancel() {
      held.cancelled = true;
      if (timer) clearInterval(timer);
    },
  }), { headers: { "content-type": "text/event-stream" } });
}

async function waitUntil(condition: () => boolean, label: string, timeoutMs = 15_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (condition()) return;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${label}`);
}

function traceHas(tracePath: string, line: string): boolean {
  return existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(line);
}

test.skipIf(SKIP_TMUX)("tui titles a session once, from its first prompt, when the next prompt interrupts the first turn", async () => {
  const root = createFixtureRoot("tui-interrupted-first-turn");
  const tracePath = join(root.root, "trace.log");
  const held: Held = { started: false, cancelled: false };
  let mainRequests = 0;
  const gateway = startDynamicFakeGateway(() => {
    mainRequests += 1;
    return mainRequests === 1 ? heldReply(held) : fakeGatewayFinalText("SECOND_ANSWER_OK");
  }, {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    // The first title request fails, so only the first-prompt record keeps a
    // second one from starting.
    titleResponses: [unauthorized(), fakeGatewayFinalText(GENERATED_TITLE)],
  });
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: { ...baseEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" },
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText(FIRST_PROMPT);
    await waitUntil(() => held.started, "the first turn's reply");
    // The main loop has collected the failed title task, so only the record
    // can stop the next prompt from starting another.
    await waitUntil(() => traceHas(tracePath, "event=title_generation_apply result=unavailable"), "the failed title task");
    await tui.sendText("now write the regression test for it");
    await waitUntil(() => held.cancelled, "the interrupted first turn");
    await waitUntil(() => traceHas(tracePath, "event=title_generation_skipped reason=already_started"), "the gate to refuse a second title");
    await tui.waitForReplyAndTurnEnd("SECOND_ANSWER_OK", 20000);
    expect(gateway.titleRequests).toHaveLength(1);
    expect(gateway.titleRequests[0]!.body).toContain("refactor the renderer loop");
    expect(sessionTitles(root)).not.toContain(GENERATED_TITLE);
    expect(lastTitle(root)).toContain("refactor the renderer loop");
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

test.skipIf(SKIP_TMUX)("tui titles the next session after /new when the first session's title failed", async () => {
  const root = createFixtureRoot("tui-new-after-failed-title", JSON.stringify({ status_line: { session: true } }));
  const gateway = startDynamicFakeGateway(_raw => fakeGatewayFinalText("MAIN_ANSWER_OK"), {
    models: [{ id: MAIN_MODEL, type: "language", tags: ["tool-use"] }],
    titleResponses: [unauthorized(), fakeGatewayFinalText(GENERATED_TITLE)],
  });
  let tui: TmuxSession | undefined;
  try {
    tui = await TmuxSession.create({
      cmd: JSON.stringify(FX_BIN),
      cwd: root.workspace,
      isolated: true,
      remainOnExit: true,
      env: baseEnv(root, gateway),
    });
    await tui.waitForStableComposer(15000);
    await tui.sendText(FIRST_PROMPT);
    await tui.waitForReplyAndTurnEnd("MAIN_ANSWER_OK", 20000);
    await waitUntil(() => gateway.titleRequests.length === 1, "the first title request");
    await tui.sendText("/new");
    await tui.waitForStableComposer(15000);
    await tui.sendText("explain the session store layout");
    await waitUntil(() => gateway.titleRequests.length === 2, "the second session's title request", 20_000);
    await tui.waitForText(GENERATED_TITLE, 15000);
    expect(gateway.titleRequests[1]!.body).toContain("explain the session store layout");
    expect(sessionTitles(root)).toContain(GENERATED_TITLE);
  } finally {
    await tui?.kill();
    gateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}, 60_000);

const GLM_SESSION_MODEL = "zai/glm-5.3";
const GLM_TITLE_MODEL = "zai/glm-5.3-flash";
const TITLE_REASONING_FUZZ_SEED = 0x73172026;
const MAX_REASONING_OPTIONS = 16;
const VALID_EFFORT_NAME = /^[A-Za-z0-9._-]{1,64}$/;
const CHAT_MODEL_TYPES = new Set(["language", "router", "virtual"]);
const PANIC_STDERR = /panic:|reached unreachable code|SIGSEGV|SIGABRT|Segmentation fault/i;
const TITLE_WAIT_TIMEOUT_MS = 15_000;

type CapturedGatewayCall = {
  seq: number;
  method: string;
  path: string;
  authorization: string | null;
  specVersion: string | null;
  model: string | null;
  body: Record<string, unknown>;
};

type ReasoningModelSpec = {
  id: string;
  efforts?: unknown[];
  reasoningOptions?: unknown;
  tokenPass?: boolean;
  tags?: string[];
  type?: string;
};

type ReasoningTurnHandlers = {
  modelsResponse: () => Response | Promise<Response>;
  creditsResponse?: () => Response;
  onMain: (call: CapturedGatewayCall, mainIndex: number) => Response | Promise<Response>;
  onTitle?: (call: CapturedGatewayCall) => Response | Promise<Response>;
};

type ReasoningTurnRecord = {
  modelsEvents: Array<{ seq: number; path: string; status: number }>;
  mainCalls: CapturedGatewayCall[];
  titleCalls: CapturedGatewayCall[];
  unexpected: Array<{ seq: number; method: string; path: string }>;
};

function createDeferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

async function waitWithTimeout<T>(promise: Promise<T>, timeoutMs: number): Promise<T | undefined> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<undefined>((resolve) => {
        timer = setTimeout(() => resolve(undefined), timeoutMs);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

function buildReasoningModelsPayload(entries: ReasoningModelSpec[]) {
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
      if (entry.tokenPass) row.token_pass = true;
      return row;
    }),
  };
}

function createIsolatedReasoningFixture(): { home: string; workspace: string } {
  const home = createIsolatedTestHome();
  const workspace = join(home, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  return { home, workspace: realpathSync(workspace) };
}

function reasoningFixtureEnv(
  fixture: { home: string; workspace: string },
  gateway: { baseUrl: string; chatUrl: string },
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    ...baseEnv({ root: fixture.home, home: fixture.home, workspace: fixture.workspace }, gateway),
    FX_MODEL: undefined,
    FX_MAX_AGENT_STEPS: "4",
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TRACE_LOG: join(fixture.home, "trace.log"),
    ...extra,
  };
}

/// Loopback gateway serving both catalog paths, credits, and language-model
/// requests across sequential runs, releasing parked replies on stop.
function startReasoningGateway() {
  let seq = 0;
  let handlers: ReasoningTurnHandlers = {
    modelsResponse: () => Response.json({ object: "list", data: [] }),
    onMain: () => fakeGatewayFinalText("MAIN_ANSWER_OK"),
  };
  let record: ReasoningTurnRecord = {
    modelsEvents: [],
    mainCalls: [],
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
        if (req.method === "GET" && (path === "/coding-agent/v1/models" || path === "/v1/models")) {
          const response = await activeHandlers.modelsResponse();
          activeRecord.modelsEvents.push({ seq: currentSeq, path, status: response.status });
          return response;
        }
        if (req.method === "GET" && path === "/coding-agent/v1/credits") {
          return activeHandlers.creditsResponse
            ? activeHandlers.creditsResponse()
            : Response.json({ balance: "10.00", total_used: "0.00", token_pass: null });
        }
        if (req.method === "POST" && path === "/v4/ai/language-model") {
          const raw = await req.text();
          const parsed = JSON.parse(raw) as unknown;
          if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
            throw new Error(`Expected JSON object body, got ${typeof parsed}`);
          }
          const call: CapturedGatewayCall = {
            seq: currentSeq,
            method: req.method,
            path,
            authorization: req.headers.get("authorization"),
            specVersion: req.headers.get("ai-language-model-specification-version"),
            model: req.headers.get("ai-language-model-id"),
            body: parsed as Record<string, unknown>,
          };
          if (raw.includes(TITLE_GENERATION_MARKER)) {
            activeRecord.titleCalls.push(call);
            return activeHandlers.onTitle ? await activeHandlers.onTitle(call) : fakeGatewayTitleDefault();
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
    reset(next: ReasoningTurnHandlers): ReasoningTurnRecord {
      drainPending();
      handlers = next;
      record = { modelsEvents: [], mainCalls: [], titleCalls: [], unexpected: [] };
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

function expectModelsBefore(record: ReasoningTurnRecord, status: number, targetSeq: number, label: string): void {
  const completed = record.modelsEvents.some((event) => event.status === status && event.seq < targetSeq);
  expect(completed, `${label}: expected catalog status ${status} before seq ${targetSeq}, saw ${JSON.stringify(record.modelsEvents)}`).toBe(true);
}

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 0x100000000;
  };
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

test("fx ask sends reasoning none for title generation when listed after index zero", async () => {
  const gateway = startReasoningGateway();
  const cases = [
    { label: "middle", efforts: ["low", "none", "high"] },
    { label: "descending-tail", efforts: ["high", "medium", "low", "none"] },
  ] as const;
  try {
    for (const entry of cases) {
      const fixture = createIsolatedReasoningFixture();
      const titleArrived = createDeferred<CapturedGatewayCall>();
      // Keep the session model distinct and without "none" so only the title model's list triggers it.
      const payload = buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: ["medium", "high"] },
        { id: TITLE_MODEL, efforts: [...entry.efforts] },
      ]);
      const record = gateway.reset({
        modelsResponse: () => Response.json(payload),
        onTitle: (call) => {
          titleArrived.resolve(call);
          return fakeGatewayFinalText("Repository summary");
        },
        onMain: async () => {
          await waitWithTimeout(titleArrived.promise, TITLE_WAIT_TIMEOUT_MS);
          return fakeGatewayFinalText("MAIN_ANSWER_OK");
        },
      });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--effort", "high", "--model", MAIN_MODEL, "Summarize this repository briefly"],
          { cwd: fixture.workspace, env: reasoningFixtureEnv(fixture, gateway), timeoutMs: 30_000 },
        );
        expect(result.timedOut, entry.label).toBe(false);
        expect(result.code, `${entry.label}: ${result.stderr}`).toBe(0);
        expect(record.unexpected, entry.label).toEqual([]);
        expect(record.mainCalls.length, entry.label).toBe(1);
        const mainCall = record.mainCalls[0]!;
        expectModelsBefore(record, 200, mainCall.seq, `${entry.label} main`);
        expectLanguageModelEnvelope(mainCall, `${entry.label} main`);
        expect(mainCall.model, entry.label).toBe(MAIN_MODEL);
        expect(mainCall.body.reasoning, entry.label).toBe("high");

        const titleCall = await waitWithTimeout(titleArrived.promise, 500);
        expect(titleCall, `${entry.label} title request missing`).toBeDefined();
        expect(record.titleCalls.length, entry.label).toBe(1);
        expectModelsBefore(record, 200, titleCall!.seq, `${entry.label} title`);
        expectLanguageModelEnvelope(titleCall!, `${entry.label} title`);
        expect(titleCall!.model, entry.label).toBe(TITLE_MODEL);
        expect(titleCall!.body.reasoning, entry.label).toBe("none");
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
  } finally {
    gateway.stop();
  }
}, 60_000);

test("fx ask preserves high effort on main chat and omits reasoning for auto and default", async () => {
  const gateway = startReasoningGateway();
  const payload = buildReasoningModelsPayload([
    { id: MAIN_MODEL, efforts: ["medium", "high"] },
    { id: TITLE_MODEL, efforts: ["high", "medium", "low", "none"] },
  ]);
  try {
    {
      const fixture = createIsolatedReasoningFixture();
      const record = gateway.reset({
        modelsResponse: () => Response.json(payload),
        onMain: (_call, mainIndex) =>
          mainIndex === 0
            ? fakeShellRun("effort_high_1", "ls", { profile: "clean" })
            : fakeGatewayFinalText("OK_HIGH"),
      });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--no-save", "--effort", "high", "--model", MAIN_MODEL, "list files"],
          { cwd: fixture.workspace, env: reasoningFixtureEnv(fixture, gateway), timeoutMs: 30_000 },
        );
        expect(result.timedOut, "effort-high").toBe(false);
        expect(result.code, `effort-high: ${result.stderr}`).toBe(0);
        expect(record.unexpected, "effort-high").toEqual([]);
        expect(record.titleCalls.length, "effort-high").toBe(0);
        expect(record.mainCalls.length, "effort-high").toBe(2);
        expectModelsBefore(record, 200, record.mainCalls[0]!.seq, "effort-high main[0]");
        for (const [step, call] of record.mainCalls.entries()) {
          expectLanguageModelEnvelope(call, `effort-high main[${step}]`);
          expect(call.model).toBe(MAIN_MODEL);
          expect(call.body.reasoning).toBe("high");
        }
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }

    for (const effortFlag of ["auto", "default"] as const) {
      const fixture = createIsolatedReasoningFixture();
      const record = gateway.reset({
        modelsResponse: () => Response.json(payload),
        onMain: () => fakeGatewayFinalText(`OK_${effortFlag}`),
      });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--no-save", "--effort", effortFlag, "--model", TITLE_MODEL, "say ok"],
          { cwd: fixture.workspace, env: reasoningFixtureEnv(fixture, gateway), timeoutMs: 30_000 },
        );
        expect(result.timedOut, effortFlag).toBe(false);
        expect(result.code, `${effortFlag}: ${result.stderr}`).toBe(0);
        expect(record.unexpected, effortFlag).toEqual([]);
        expect(record.titleCalls.length, effortFlag).toBe(0);
        expect(record.mainCalls.length, effortFlag).toBe(1);
        const call = record.mainCalls[0]!;
        expectLanguageModelEnvelope(call, effortFlag);
        expect(call.model, effortFlag).toBe(TITLE_MODEL);
        expect(call.body.reasoning, effortFlag).toBeUndefined();
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
  } finally {
    gateway.stop();
  }
}, 60_000);

test("fx ask omits title reasoning when the title model does not list none", async () => {
  const gateway = startReasoningGateway();
  const sessionWithNone = ["none", "low", "medium", "high"];
  const cases: Array<{
    label: string;
    sessionModel: string;
    expectedTitleModel: string;
    payload: ReturnType<typeof buildReasoningModelsPayload>;
    tokenPass?: boolean;
  }> = [
    {
      label: "low-high",
      sessionModel: MAIN_MODEL,
      expectedTitleModel: TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: sessionWithNone },
        { id: TITLE_MODEL, efforts: ["low", "high"] },
      ]),
    },
    {
      label: "minimal-low",
      sessionModel: MAIN_MODEL,
      expectedTitleModel: TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: sessionWithNone },
        { id: TITLE_MODEL, efforts: ["minimal", "low"] },
      ]),
    },
    {
      label: "descending-no-none",
      sessionModel: MAIN_MODEL,
      expectedTitleModel: TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: sessionWithNone },
        { id: TITLE_MODEL, efforts: ["high", "medium", "low"] },
      ]),
    },
    {
      label: "unranked-only",
      sessionModel: MAIN_MODEL,
      expectedTitleModel: TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: sessionWithNone },
        { id: TITLE_MODEL, efforts: ["future-tier", "custom-tier"] },
      ]),
    },
    {
      label: "toggle-only",
      sessionModel: MAIN_MODEL,
      expectedTitleModel: TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: sessionWithNone },
        { id: TITLE_MODEL, reasoningOptions: [{ type: "toggle" }] },
      ]),
    },
    {
      label: "missing-reasoning-options",
      sessionModel: MAIN_MODEL,
      expectedTitleModel: TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: MAIN_MODEL, efforts: sessionWithNone },
        { id: TITLE_MODEL },
      ]),
    },
    {
      label: "split-token-pass",
      sessionModel: GLM_SESSION_MODEL,
      expectedTitleModel: GLM_TITLE_MODEL,
      payload: buildReasoningModelsPayload([
        { id: TITLE_MODEL, efforts: ["high", "medium", "low", "none"] },
        { id: GLM_SESSION_MODEL, efforts: ["none", "low", "high"], tokenPass: true },
        { id: GLM_TITLE_MODEL, efforts: ["low", "high"], tokenPass: true },
      ]),
      tokenPass: true,
    },
  ];
  try {
    for (const entry of cases) {
      const fixture = createIsolatedReasoningFixture();
      const titleArrived = createDeferred<CapturedGatewayCall>();
      const record = gateway.reset({
        modelsResponse: () => Response.json(entry.payload),
        creditsResponse: entry.tokenPass
          ? () => Response.json({
              balance: "10.00",
              total_used: "0.00",
              token_pass: { remaining: "10.00", resets_at: "2027-01-01T00:00:00.000Z" },
            })
          : undefined,
        onTitle: (call) => {
          titleArrived.resolve(call);
          return fakeGatewayFinalText("Project overview");
        },
        onMain: async () => {
          await waitWithTimeout(titleArrived.promise, TITLE_WAIT_TIMEOUT_MS);
          return fakeGatewayFinalText("MAIN_ANSWER_OK");
        },
      });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--model", entry.sessionModel, "Summarize this repository structure"],
          { cwd: fixture.workspace, env: reasoningFixtureEnv(fixture, gateway), timeoutMs: 30_000 },
        );
        expect(result.timedOut, entry.label).toBe(false);
        expect(result.code, `${entry.label}: ${result.stderr}`).toBe(0);
        expect(record.unexpected, entry.label).toEqual([]);
        const titleCall = await waitWithTimeout(titleArrived.promise, 500);
        expect(titleCall, `${entry.label} title request missing`).toBeDefined();
        expect(record.titleCalls.length, entry.label).toBe(1);
        expectModelsBefore(record, 200, titleCall!.seq, `${entry.label} title`);
        expectLanguageModelEnvelope(titleCall!, `${entry.label} title`);
        expect(titleCall!.model, entry.label).toBe(entry.expectedTitleModel);
        expect(titleCall!.body.reasoning, entry.label).toBeUndefined();
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
  } finally {
    gateway.stop();
  }
}, 60_000);

test("fx ask title reasoning matches gateway catalog across seeded random model lists", async () => {
  const rand = mulberry32(TITLE_REASONING_FUZZ_SEED);
  const randInt = (lo: number, hi: number) => lo + Math.floor(rand() * (hi - lo + 1));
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
    "custom-a",
    "future-tier",
    "deep",
    "auto",
    "adaptive",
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
    "omit-title",
    "mixed-raw",
    "over-cap-efforts",
    "second-effort-block",
  ] as const);

  type FuzzCase = { label: string; status: number; rawBody: string };
  const cases: FuzzCase[] = shapes.map((shape, index) => {
    const fillerCount = randInt(1, 25);
    const entries: ReasoningModelSpec[] = Array.from({ length: fillerCount }, (_, k) => ({
      id: `fuzz/model-${k}`,
    }));
    if (rand() < 0.75) {
      entries.splice(randInt(0, entries.length), 0, {
        id: MAIN_MODEL,
        efforts: rand() < 0.5 ? ["none", "high"] : ["low", "high"],
      });
    }
    if (shape !== "omit-title") {
      const titleEntry: ReasoningModelSpec = { id: TITLE_MODEL };
      if (shape === "efforts-with-none") {
        titleEntry.efforts = shuffle(["none", ...shuffle(nonNonePool).slice(0, randInt(1, 6))]);
      } else if (shape === "efforts-with-none-dups") {
        titleEntry.efforts = shuffle([
          "none",
          "none",
          "low",
          "low",
          ...Array.from({ length: randInt(1, 4) }, () => pick(effortPool)),
        ]);
      } else if (shape === "efforts-no-none") {
        titleEntry.efforts = shuffle(nonNonePool).slice(0, randInt(1, 5));
      } else if (shape === "efforts-dups") {
        titleEntry.efforts = Array.from({ length: randInt(4, 10) }, () => pick(effortPool));
      } else if (shape === "empty-efforts") {
        titleEntry.efforts = [];
      } else if (shape === "toggle-only") {
        titleEntry.reasoningOptions = [{ type: "toggle" }];
      } else if (shape === "toggle-with-none") {
        titleEntry.reasoningOptions = [{ type: "toggle", values: ["none"] }];
      } else if (shape === "mixed-raw") {
        titleEntry.reasoningOptions = [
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
        titleEntry.efforts = values;
      } else if (shape === "second-effort-block") {
        titleEntry.reasoningOptions = [
          { type: "effort", values: shuffle(nonNonePool).slice(0, randInt(1, 4)) },
          { type: "effort", values: ["none", ...shuffle(nonNonePool).slice(0, 2)] },
        ];
      }
      entries.splice(randInt(0, entries.length), 0, titleEntry);
    }
    while (entries.length > 25) {
      const dropIndex = entries.findIndex((item) => item.id.startsWith("fuzz/"));
      if (dropIndex < 0) break;
      entries.splice(dropIndex, 1);
    }
    return {
      label: `iter-${index}-${shape}`,
      status: 200,
      rawBody: JSON.stringify(buildReasoningModelsPayload(entries)),
    };
  });
  cases.push(
    { label: "iter-13-empty-catalog", status: 200, rawBody: JSON.stringify({ object: "list", data: [] }) },
    { label: "iter-14-malformed-json", status: 200, rawBody: '{"object":"list","data":[{"id":"openai/gpt-5.6-luna"' },
    { label: "iter-15-invalid-data", status: 200, rawBody: JSON.stringify({ object: "list", data: null }) },
    { label: "iter-16-http-500", status: 500, rawBody: JSON.stringify({ error: "catalog unavailable" }) },
  );

  const gateway = startReasoningGateway();
  try {
    for (const [index, entry] of cases.entries()) {
      const fixture = createIsolatedReasoningFixture();
      const titleArrived = createDeferred<CapturedGatewayCall>();
      const modelsPath = index % 2 === 0 ? "/coding-agent/v1/models" : "/v1/models";
      const expectedNone = entry.status === 200 && catalogAdvertisesNone(entry.rawBody, TITLE_MODEL);
      const replyMarker = `FUZZ_OK_${index}`;
      const record = gateway.reset({
        modelsResponse: () => new Response(entry.rawBody, {
          status: entry.status,
          headers: { "content-type": "application/json" },
        }),
        onTitle: (call) => {
          titleArrived.resolve(call);
          return fakeGatewayFinalText("Fuzz session title");
        },
        onMain: async () => {
          await waitWithTimeout(titleArrived.promise, TITLE_WAIT_TIMEOUT_MS);
          return fakeGatewayFinalText(replyMarker);
        },
      });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--model", MAIN_MODEL, `Describe catalog case ${index}`],
          {
            cwd: fixture.workspace,
            env: reasoningFixtureEnv(fixture, gateway, {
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
        expect(record.mainCalls.length, entry.label).toBe(1);
        expectLanguageModelEnvelope(record.mainCalls[0]!, `${entry.label} main`);
        expect(record.mainCalls[0]!.body.reasoning, `${entry.label} main reasoning`).toBeUndefined();

        const titleCall = await waitWithTimeout(titleArrived.promise, 500);
        expect(titleCall, `${entry.label} title request missing`).toBeDefined();
        expect(record.titleCalls.length, entry.label).toBe(1);
        expectModelsBefore(record, entry.status, titleCall!.seq, `${entry.label} title`);
        expectLanguageModelEnvelope(titleCall!, `${entry.label} title`);
        expect(titleCall!.model, entry.label).toBe(TITLE_MODEL);
        expect(titleCall!.body.reasoning, `${entry.label} expectedNone=${expectedNone}`).toBe(
          expectedNone ? "none" : undefined,
        );
      } finally {
        cleanupIsolatedTestHome(fixture.home);
      }
    }
  } finally {
    gateway.stop();
  }
}, 90_000);
