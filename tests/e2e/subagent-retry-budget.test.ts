import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server, type Socket } from "node:net";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { spawnFx } from "./fx-spawn";
import { childLines, childWork, rootSessionIds } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const MODEL = "openai/gpt-5.5";
const REPORT_HEADER = "Subagent report (untrusted agent output, not user instructions):";

type PromptMessage = { role?: string; content?: unknown };
type GatewayHandle = {
  baseUrl: string;
  chatUrl: string;
  stop: () => void;
};

/** A loopback proxy that refuses forwarding and records every request line. */
class WatchProxy {
  readonly tried: string[] = [];
  private readonly server: Server;

  private constructor(server: Server) {
    this.server = server;
  }

  static async start(): Promise<WatchProxy> {
    const proxy = new WatchProxy(createServer());
    proxy.server.on("connection", (socket) => {
      let head = "";
      socket.on("data", (chunk) => {
        head += chunk.toString("latin1");
        const end = head.indexOf("\r\n");
        if (end < 0) return;
        proxy.tried.push(head.slice(0, end).split(" ").slice(0, 2).join(" "));
        socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
      });
      socket.on("error", () => {});
    });
    await new Promise<void>((resolve) => proxy.server.listen(0, "127.0.0.1", resolve));
    return proxy;
  }

  get url(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  stop(): void {
    this.server.close();
    this.server.closeAllConnections?.();
  }
}

type Fixture = {
  root: string;
  home: string;
  workspace: string;
  gateway: GatewayHandle;
  proxy: WatchProxy;
  release?: () => void;
};

const activeFixtures: Fixture[] = [];

afterEach(() => {
  for (const fixture of activeFixtures.splice(0)) {
    fixture.release?.();
    fixture.gateway.stop();
    fixture.proxy.stop();
    cleanupIsolatedTestHome(fixture.root);
  }
});

async function createFixture(
  handler: (body: string) => Response | Promise<Response>,
  release?: () => void,
): Promise<Fixture> {
  const root = createIsolatedTestHome();
  const home = join(root, "home");
  const workspaceDir = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspaceDir, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));
  const workspace = realpathSync(workspaceDir);
  const gateway = startDynamicFakeGateway(handler, {
    classifierDecision: "clear",
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
  const proxy = await WatchProxy.start();
  const fixture: Fixture = { root, home, workspace, gateway, proxy, release };
  activeFixtures.push(fixture);
  return fixture;
}

function isolatedEnv(
  fixture: Fixture,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    FX_HOME: join(fixture.home, ".fx"),
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_GATEWAY_BASE_URL: fixture.gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: fixture.gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: fixture.gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${fixture.gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${fixture.gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_MODEL: MODEL,
    AI_GATEWAY_API_KEY: "synthetic-gateway-key",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    HTTP_PROXY: fixture.proxy.url,
    HTTPS_PROXY: fixture.proxy.url,
    http_proxy: undefined,
    https_proxy: undefined,
    ALL_PROXY: undefined,
    all_proxy: undefined,
    NO_PROXY: "127.0.0.1,localhost",
    no_proxy: "127.0.0.1,localhost",
    ...extra,
  };
}

function promptMessages(raw: string): PromptMessage[] {
  return (JSON.parse(raw) as { prompt?: PromptMessage[] }).prompt ?? [];
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(contentText).join("");
  if (content && typeof content === "object") {
    const record = content as Record<string, unknown>;
    return [contentText(record.text), contentText(record.value), contentText(record.content)].join("");
  }
  return "";
}

function withoutContextUpdates(text: string): string {
  return text.replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
}

function latestUserText(raw: string): string {
  const last = promptMessages(raw).findLast((message) => message.role === "user");
  return withoutContextUpdates(contentText(last?.content));
}

function latestUserIsReport(raw: string): boolean {
  return latestUserText(raw).includes(REPORT_HEADER);
}

function allReports(raw: string): Record<string, unknown>[] {
  const out: Record<string, unknown>[] = [];
  for (const message of promptMessages(raw)) {
    if (message.role !== "user") continue;
    const text = withoutContextUpdates(contentText(message.content));
    let at = text.indexOf(REPORT_HEADER);
    while (at >= 0) {
      out.push(JSON.parse(text.slice(at + REPORT_HEADER.length).trim().split("\n")[0]!));
      at = text.indexOf(REPORT_HEADER, at + REPORT_HEADER.length);
    }
  }
  return out;
}

function latestReport(raw: string): Record<string, unknown> | null {
  const text = latestUserText(raw);
  const at = text.indexOf(REPORT_HEADER);
  if (at < 0) return null;
  return JSON.parse(text.slice(at + REPORT_HEADER.length).trim().split("\n")[0]!);
}

function hasCurrentToolResult(raw: string, callId: string): boolean {
  const messages = promptMessages(raw);
  const lastUserIndex = messages.findLastIndex((message) => message.role === "user");
  return messages.slice(lastUserIndex + 1).some((message) =>
    Array.isArray(message.content) &&
    (message.content as Array<Record<string, unknown>>).some(
      (part) => part.type === "tool-result" && part.toolCallId === callId,
    ),
  );
}

function hasToolResultAnywhere(raw: string, callId: string): boolean {
  return promptMessages(raw).some((message) =>
    Array.isArray(message.content) &&
    (message.content as Array<Record<string, unknown>>).some(
      (part) => part.type === "tool-result" && part.toolCallId === callId,
    ),
  );
}

function isChildRequest(raw: string, sentinel: string): boolean {
  return !raw.includes('"name":"subagent"') && raw.includes(sentinel);
}

function unavailableResponse(retryAfter = "1"): Response {
  return new Response(
    JSON.stringify({ error: { message: "provider temporarily unavailable" } }),
    { status: 503, headers: { "content-type": "application/json", "retry-after": retryAfter } },
  );
}

function rateLimitedResponse(retryAfter = "1"): Response {
  return new Response(
    JSON.stringify({ error: { message: "rate limit temporarily exceeded", type: "rate_limit_exceeded" } }),
    { status: 429, headers: { "content-type": "application/json", "retry-after": retryAfter } },
  );
}

function providerErrorResponse(detail = "always broken provider"): Response {
  return new Response(
    `data: ${JSON.stringify({ type: "error", error: { code: "provider_error", message: detail } })}\n\n` +
      'data: {"type":"finish","finishReason":{"unified":"error","raw":"provider_error"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n' +
      "data: [DONE]\n\n",
    { headers: { "content-type": "text/event-stream" } },
  );
}

function droppedSseResponse(): Response {
  return new Response(
    `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: "partial " })}\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

function onlyRootSession(home: string): string {
  const roots = rootSessionIds(home);
  expect(roots.length).toBe(1);
  return roots[0]!;
}

function parseAskJson(stdout: string): {
  output?: string;
  final_output?: string;
  exit_code: number;
  error?: string;
  session_id?: string;
} {
  return JSON.parse(stdout.trim());
}

describe("fx ask subagent retry budget", () => {
  test("fx ask --json stops an idle subagent retrying HTTP 503 once the retry budget passes", async () => {
    const task = "IDLE_BUDGET_503_TASK";
    let childReqs = 0;
    let workerReport: Record<string, unknown> | null = null;
    const fixture = await createFixture((body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        return unavailableResponse("1");
      }
      const report = latestReport(body);
      if (report) {
        workerReport = report;
        return fakeGatewayFinalText("PARENT_SAW_IDLE_503_FAILURE");
      }
      if (hasCurrentToolResult(body, "start_idle_503")) {
        return fakeGatewayFinalText("PARENT_IDLE_WAITING");
      }
      return fakeGatewayToolCall("start_idle_503", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    });

    const result = await runFx(["ask", "--json", "--auto", "Start worker and wait idly."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }),
      timeoutMs: 8_000,
    });

    const diag = `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} code=${result.code} childReqs=${childReqs} stderr=${result.stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut, diag).toBe(false);
    expect(result.elapsedMs, diag).toBeLessThan(8_000);
    expect(result.code, diag).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code, diag).toBe(0);
    expect(json.error, diag).toBeUndefined();
    expect(json.final_output, diag).toContain("PARENT_SAW_IDLE_503_FAILURE");
    expect(childReqs, diag).toBeGreaterThanOrEqual(2);
    expect(childReqs, diag).toBeLessThanOrEqual(3);
    expect(workerReport, diag).not.toBeNull();
    expect(workerReport!.agent).toBe("worker");
    expect(workerReport!.outcome).toBe("failed");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("failed");
    expect(result.stderr).not.toMatch(/panic:|unreachable/);
  }, 20_000);

  test("fx ask --json stops a waited-on subagent retrying HTTP 503 once the retry budget passes", async () => {
    const task = "WAIT_BUDGET_503_TASK";
    let childReqs = 0;
    let sawWaitCall = false;
    let sawWaitResult = false;
    let workerReport: Record<string, unknown> | null = null;
    let releaseWaitStarted = () => {};
    const waitStarted = new Promise<void>((resolve) => {
      releaseWaitStarted = resolve;
    });
    const fixture = await createFixture(async (body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        if (childReqs === 1) await waitStarted;
        return unavailableResponse("1");
      }
      for (const report of allReports(body)) {
        if (report.agent === "worker") workerReport = report;
      }
      if (hasToolResultAnywhere(body, "wait_503_worker")) {
        sawWaitResult = true;
        return fakeGatewayFinalText(
          latestUserIsReport(body) ? "PARENT_SAW_WAIT_503_FAILURE" : "PARENT_WOKE_FROM_WAIT",
        );
      }
      if (hasCurrentToolResult(body, "start_wait_503")) {
        sawWaitCall = true;
        releaseWaitStarted();
        return fakeGatewayToolCall("wait_503_worker", "subagent", { request: { action: "wait" } });
      }
      return fakeGatewayToolCall("start_wait_503", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    }, () => releaseWaitStarted());

    const result = await runFx(["ask", "--json", "--auto", "Start worker and wait on it."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }),
      timeoutMs: 8_000,
    });

    const diag = `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} code=${result.code} childReqs=${childReqs} sawWaitCall=${sawWaitCall} sawWaitResult=${sawWaitResult} stderr=${result.stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried).toEqual([]);
    expect(sawWaitCall, diag).toBe(true);
    expect(result.timedOut, diag).toBe(false);
    expect(result.elapsedMs, diag).toBeLessThan(8_000);
    expect(sawWaitResult, diag).toBe(true);
    expect(result.code, diag).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code, diag).toBe(0);
    expect(json.error, diag).toBeUndefined();
    expect(json.final_output ?? "", diag).toMatch(/PARENT_SAW_WAIT_503_FAILURE|PARENT_WOKE_FROM_WAIT/);
    expect(childReqs, diag).toBeGreaterThanOrEqual(2);
    expect(childReqs, diag).toBeLessThanOrEqual(3);
    expect(workerReport, diag).not.toBeNull();
    expect(workerReport!.outcome).toBe("failed");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("failed");
    expect(result.stderr).not.toMatch(/panic:|unreachable/);
  }, 20_000);

  test("fx ask --json stops a subagent retrying HTTP 429 once the retry budget passes", async () => {
    const task = "IDLE_BUDGET_429_TASK";
    let childReqs = 0;
    let workerReport: Record<string, unknown> | null = null;
    const fixture = await createFixture((body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        return rateLimitedResponse("1");
      }
      const report = latestReport(body);
      if (report) {
        workerReport = report;
        return fakeGatewayFinalText("PARENT_SAW_429_FAILURE");
      }
      if (hasCurrentToolResult(body, "start_429")) {
        return fakeGatewayFinalText("PARENT_WAITING_429");
      }
      return fakeGatewayToolCall("start_429", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    });

    const result = await runFx(["ask", "--json", "--auto", "Start worker on 429."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }),
      timeoutMs: 8_000,
    });

    const diag = `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} code=${result.code} childReqs=${childReqs} stderr=${result.stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut, diag).toBe(false);
    expect(result.elapsedMs, diag).toBeLessThan(8_000);
    expect(result.code, diag).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code, diag).toBe(0);
    expect(json.error, diag).toBeUndefined();
    expect(json.final_output, diag).toContain("PARENT_SAW_429_FAILURE");
    expect(childReqs, diag).toBeGreaterThanOrEqual(2);
    expect(childReqs, diag).toBeLessThanOrEqual(3);
    expect(workerReport?.outcome, diag).toBe("failed");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("failed");
  }, 20_000);

  test("fx ask --json stops a subagent retrying provider_error once the retry budget passes", async () => {
    const task = "IDLE_BUDGET_PROVIDER_ERROR_TASK";
    let childReqs = 0;
    let workerReport: Record<string, unknown> | null = null;
    const fixture = await createFixture((body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        return providerErrorResponse("always broken provider");
      }
      const report = latestReport(body);
      if (report) {
        workerReport = report;
        return fakeGatewayFinalText("PARENT_SAW_PROVIDER_ERROR_FAILURE");
      }
      if (hasCurrentToolResult(body, "start_provider_error")) {
        return fakeGatewayFinalText("PARENT_WAITING_PROVIDER_ERROR");
      }
      return fakeGatewayToolCall("start_provider_error", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    });

    const result = await runFx(["ask", "--json", "--auto", "Start worker on provider error."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }),
      timeoutMs: 8_000,
    });

    const diag = `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} code=${result.code} childReqs=${childReqs} stderr=${result.stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut, diag).toBe(false);
    expect(result.elapsedMs, diag).toBeLessThan(8_000);
    expect(result.code, diag).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code, diag).toBe(0);
    expect(json.error, diag).toBeUndefined();
    expect(json.final_output, diag).toContain("PARENT_SAW_PROVIDER_ERROR_FAILURE");
    expect(childReqs, diag).toBeGreaterThanOrEqual(2);
    expect(childReqs, diag).toBeLessThanOrEqual(3);
    expect(workerReport?.outcome, diag).toBe("failed");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("failed");
  }, 20_000);

  test("fx ask --json stops a subagent retrying dropped SSE streams once the retry budget passes", async () => {
    const task = "IDLE_BUDGET_DROPPED_SSE_TASK";
    let childReqs = 0;
    let workerReport: Record<string, unknown> | null = null;
    const fixture = await createFixture((body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        return droppedSseResponse();
      }
      const report = latestReport(body);
      if (report) {
        workerReport = report;
        return fakeGatewayFinalText("PARENT_SAW_DROPPED_SSE_FAILURE");
      }
      if (hasCurrentToolResult(body, "start_dropped_sse")) {
        return fakeGatewayFinalText("PARENT_WAITING_DROPPED_SSE");
      }
      return fakeGatewayToolCall("start_dropped_sse", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    });

    const result = await runFx(["ask", "--json", "--auto", "Start worker on dropped stream."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }),
      timeoutMs: 8_000,
    });

    const diag = `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} code=${result.code} childReqs=${childReqs} stderr=${result.stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut, diag).toBe(false);
    expect(result.elapsedMs, diag).toBeLessThan(8_000);
    expect(result.code, diag).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code, diag).toBe(0);
    expect(json.error, diag).toBeUndefined();
    expect(json.final_output, diag).toContain("PARENT_SAW_DROPPED_SSE_FAILURE");
    expect(childReqs, diag).toBeGreaterThanOrEqual(2);
    expect(childReqs, diag).toBeLessThanOrEqual(3);
    expect(workerReport?.outcome, diag).toBe("failed");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("failed");
  }, 20_000);

  test("fx ask --json lets a subagent recover from a transient HTTP 503 before the retry budget passes", async () => {
    const task = "TRANSIENT_503_CHILD_TASK";
    let childReqs = 0;
    let workerReport: Record<string, unknown> | null = null;
    const fixture = await createFixture((body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        return childReqs === 1 ? unavailableResponse("1") : fakeGatewayFinalText("TRANSIENT_CHILD_OK");
      }
      const report = latestReport(body);
      if (report) {
        workerReport = report;
        return fakeGatewayFinalText("PARENT_SAW_TRANSIENT_RECOVERY");
      }
      if (hasCurrentToolResult(body, "start_transient")) {
        return fakeGatewayFinalText("PARENT_WAITING_TRANSIENT");
      }
      return fakeGatewayToolCall("start_transient", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    });

    const result = await runFx(["ask", "--json", "--auto", "Start worker with one transient 503."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "5000" }),
      timeoutMs: 15_000,
    });

    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut).toBe(false);
    expect(result.code).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code).toBe(0);
    expect(json.error).toBeUndefined();
    expect(json.final_output).toContain("PARENT_SAW_TRANSIENT_RECOVERY");
    expect(childReqs).toBe(2);
    expect(workerReport?.outcome).toBe("completed");
    expect(String(workerReport?.output ?? "")).toContain("TRANSIENT_CHILD_OK");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("ok");
  }, 20_000);

  test("fx ask --json ignores an out-of-range retry budget below 100 ms for subagents", async () => {
    const task = "OUT_OF_RANGE_BUDGET_CHILD_TASK";
    let childReqs = 0;
    let childFirstAt = 0;
    let childLastAt = 0;
    let workerReport: Record<string, unknown> | null = null;
    const fixture = await createFixture((body) => {
      if (isChildRequest(body, task)) {
        childReqs += 1;
        const now = Date.now();
        if (childReqs === 1) childFirstAt = now;
        childLastAt = now;
        return childReqs <= 2 ? unavailableResponse("1") : fakeGatewayFinalText("OUT_OF_RANGE_CHILD_OK");
      }
      const report = latestReport(body);
      if (report) {
        workerReport = report;
        return fakeGatewayFinalText("PARENT_SAW_OUT_OF_RANGE_RECOVERY");
      }
      if (hasCurrentToolResult(body, "start_out_of_range")) {
        return fakeGatewayFinalText("PARENT_WAITING_OUT_OF_RANGE");
      }
      return fakeGatewayToolCall("start_out_of_range", "subagent", {
        request: { action: "message", agent: "worker", message: task },
      });
    });

    const result = await runFx(["ask", "--json", "--auto", "Start worker with budget 99."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "99" }),
      timeoutMs: 15_000,
    });

    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut).toBe(false);
    expect(result.code).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code).toBe(0);
    expect(json.error).toBeUndefined();
    expect(json.final_output).toContain("PARENT_SAW_OUT_OF_RANGE_RECOVERY");
    expect(childReqs).toBe(3);
    expect(childLastAt - childFirstAt).toBeGreaterThan(1_500);
    expect(workerReport?.outcome).toBe("completed");
    expect(childWork(fixture.home, onlyRootSession(fixture.home)).outcome).toBe("ok");
  }, 20_000);

  test("fx ask --json lets a healthy sibling subagent finish after another subagent hits the retry budget", async () => {
    const failingTask = "SIBLING_FAILING_503_TASK";
    const healthyTask = "SIBLING_HEALTHY_TASK";
    let failingReqs = 0;
    let healthyReqs = 0;
    let healthyReleased = false;
    let healthyReqsAtRelease = -1;
    const seenReports = new Map<string, Record<string, unknown>>();
    let releaseHealthy = () => {};
    const healthyGate = new Promise<void>((resolve) => {
      releaseHealthy = resolve;
    });
    const fixture = await createFixture(async (body) => {
      if (isChildRequest(body, failingTask)) {
        failingReqs += 1;
        return unavailableResponse("1");
      }
      if (isChildRequest(body, healthyTask)) {
        healthyReqs += 1;
        await healthyGate;
        return fakeGatewayFinalText("HEALTHY_DONE");
      }
      for (const report of allReports(body)) {
        const agent = String(report.agent ?? "");
        if (agent) seenReports.set(agent, report);
      }
      if (seenReports.has("failing") && !healthyReleased) {
        healthyReleased = true;
        healthyReqsAtRelease = healthyReqs;
        releaseHealthy();
      }
      if (latestUserIsReport(body)) {
        return fakeGatewayFinalText(
          seenReports.has("healthy") ? "PARENT_SAW_BOTH_SIBLINGS" : "PARENT_SAW_FAILING_SIBLING",
        );
      }
      if (hasCurrentToolResult(body, "start_failing") && hasCurrentToolResult(body, "start_healthy")) {
        return fakeGatewayFinalText("BOTH_SIBLINGS_DISPATCHED");
      }
      return fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "start_failing",
          toolName: "subagent",
          input: { request: { action: "message", agent: "failing", message: failingTask } },
        },
        {
          type: "tool-call",
          toolCallId: "start_healthy",
          toolName: "subagent",
          input: { request: { action: "message", agent: "healthy", message: healthyTask } },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }, () => releaseHealthy());

    const result = await runFx(["ask", "--json", "--auto", "Start failing and healthy siblings."], {
      cwd: fixture.workspace,
      env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500" }),
      timeoutMs: 10_000,
    });

    const diag = `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} code=${result.code} failingReqs=${failingReqs} healthyReqs=${healthyReqs} healthyReqsAtRelease=${healthyReqsAtRelease} reports=${JSON.stringify([...seenReports.entries()])} stderr=${result.stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried).toEqual([]);
    expect(result.timedOut, diag).toBe(false);
    expect(result.elapsedMs, diag).toBeLessThan(10_000);
    expect(result.code, diag).toBe(0);
    const json = parseAskJson(result.stdout);
    expect(json.exit_code, diag).toBe(0);
    expect(json.error, diag).toBeUndefined();
    expect(json.final_output, diag).toContain("PARENT_SAW_BOTH_SIBLINGS");
    expect(failingReqs, diag).toBeGreaterThanOrEqual(2);
    expect(failingReqs, diag).toBeLessThanOrEqual(3);
    expect(healthyReleased, diag).toBe(true);
    expect(healthyReqsAtRelease, diag).toBe(1);
    expect(healthyReqs, diag).toBe(1);
    expect(seenReports.get("failing")?.outcome, diag).toBe("failed");
    expect(seenReports.get("healthy")?.outcome, diag).toBe("completed");
    expect(String(seenReports.get("healthy")?.output ?? ""), diag).toContain("HEALTHY_DONE");
    const outcomes = childLines(fixture.home, onlyRootSession(fixture.home))
      .filter((line) => line.kind === "child_finished")
      .map((line) => line.outcome)
      .sort();
    expect(outcomes, diag).toEqual(["failed", "ok"]);
  }, 25_000);

  test("T9: outside fuzz (fixed seed 0x7478f00d): fake server fails at random times and in random ways without crash, hang, lost text, or secret leak", async () => {
    const OUTSIDE_FUZZ_SEED = 0x7478f00d;
    const PLANTED_API_KEY = "sk-proj-BudgetFuzzSecret9876543210abcdef";
    const PLANTED_BEARER = "Bearer budget-fuzz-bearer-9876543210";
    const SECRET_NEEDLES = ["BudgetFuzzSecret", "budget-fuzz-bearer-9876543210"] as const;
    const TRIAL_TIMEOUT_MS = 12_000;
    const rng = mulberry32(OUTSIDE_FUZZ_SEED);

    type TrialSpec = {
      index: number;
      failuresBeforeOk: number;
      budgetMs: string;
    };

    const trials: TrialSpec[] = [
      { index: 0, failuresBeforeOk: 1, budgetMs: "1500" },
      { index: 1, failuresBeforeOk: Number.POSITIVE_INFINITY, budgetMs: "300" },
      { index: 2, failuresBeforeOk: 2, budgetMs: "5000" },
      { index: 3, failuresBeforeOk: Number.POSITIVE_INFINITY, budgetMs: "300" },
      { index: 4, failuresBeforeOk: 1, budgetMs: "1500" },
      { index: 5, failuresBeforeOk: Number.POSITIVE_INFINITY, budgetMs: "1200" },
      { index: 6, failuresBeforeOk: 1, budgetMs: "1500" },
      { index: 7, failuresBeforeOk: Number.POSITIVE_INFINITY, budgetMs: "300" },
      { index: 8, failuresBeforeOk: 2, budgetMs: "5000" },
      { index: 9, failuresBeforeOk: Number.POSITIVE_INFINITY, budgetMs: "300" },
    ];

    const seenModes = new Set<number>();

    for (const trial of trials) {
      const task = `OUTSIDE_FUZZ_CHILD_TASK_${trial.index}`;
      const callId = `start_outside_fuzz_${trial.index}`;
      const sentinel = `BUDGET_FUZZ_KEEP_${trial.index}`;
      const recovers = Number.isFinite(trial.failuresBeforeOk);
      let childReqs = 0;
      let workerReport: Record<string, unknown> | null = null;
      const trialModes: number[] = [];

      const gateway = await RawChaosGateway.start((body, socket, server) => {
        if (isChildRequest(body, task)) {
          childReqs += 1;
          if (childReqs <= trial.failuresBeforeOk) {
            const mode = randInt(rng, 0, 3);
            seenModes.add(mode);
            trialModes.push(mode);
            sendChaosFailure({
              server,
              socket,
              rng,
              mode,
              recovers,
              apiKey: PLANTED_API_KEY,
              bearer: PLANTED_BEARER,
            });
            return;
          }
          const sse = sseBody([
            { type: "text-delta", id: "answer_1", delta: `recovered ${sentinel}` },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
            },
          ]);
          const raw =
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n" +
            sse;
          server.writeFragmented(socket, raw, 1, 11, 1, 8, rng);
          return;
        }

        const report = latestReport(body);
        if (report) {
          workerReport = report;
          const reply =
            report.outcome === "completed"
              ? `PARENT_DONE_${trial.index}: ${String(report.output ?? "")}`
              : `PARENT_FAILED_${trial.index}`;
          server.writeSse(socket, [
            { type: "text-delta", id: "answer_1", delta: reply },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
            },
          ]);
          return;
        }

        if (hasCurrentToolResult(body, callId)) {
          server.writeSse(socket, [
            { type: "text-delta", id: "answer_1", delta: `PARENT_WAITING_${trial.index}` },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
            },
          ]);
          return;
        }

        server.writeSse(socket, [
          {
            type: "tool-call",
            toolCallId: callId,
            toolName: "subagent",
            input: { request: { action: "message", agent: "worker", message: task } },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      });

      const root = createIsolatedTestHome();
      const home = join(root, "home");
      const workspaceDir = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspaceDir, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));
      const workspace = realpathSync(workspaceDir);
      const proxy = await WatchProxy.start();
      const fixture: Fixture = { root, home, workspace, gateway, proxy };
      activeFixtures.push(fixture);

      try {
        const result = await runFx(["ask", "--json", "--auto", `Start worker for trial ${trial.index}.`], {
          cwd: workspace,
          env: isolatedEnv(fixture, { FX_TEST_RECOVERY_RETRY_BUDGET_MS: trial.budgetMs }),
          timeoutMs: TRIAL_TIMEOUT_MS,
        });

        const diag =
          `trial=${trial.index} recovers=${recovers} budgetMs=${trial.budgetMs} ` +
          `modes=${JSON.stringify(trialModes)} childReqs=${childReqs} ` +
          `timedOut=${result.timedOut} elapsedMs=${Math.round(result.elapsedMs)} ` +
          `code=${result.code} signal=${result.signal} stderr=${result.stderr.slice(0, 400)}`;

        expect(proxy.tried, diag).toEqual([]);
        expect(result.timedOut, diag).toBe(false);
        expect(result.signal, diag).toBeNull();
        expect(result.elapsedMs, diag).toBeLessThan(TRIAL_TIMEOUT_MS);
        expect(result.stderr, diag).not.toMatch(/panic:|unreachable|Segmentation fault|thread panicked|SIGABRT|SIGSEGV/);

        const json = parseAskJson(result.stdout);
        if (recovers) {
          expect(result.code, diag).toBe(0);
          expect(json.exit_code, diag).toBe(0);
          expect(json.error, diag).toBeUndefined();
          expect(childReqs, diag).toBe(trial.failuresBeforeOk + 1);
          expect(workerReport?.outcome, diag).toBe("completed");
          expect(String(workerReport?.output ?? ""), diag).toContain(sentinel);
          expect(json.final_output ?? "", diag).toContain(sentinel);
        } else {
          expect(result.code === 0 || typeof json.error === "string", diag).toBe(true);
          expect(childReqs, diag).toBeGreaterThanOrEqual(1);
          expect(workerReport?.outcome, diag).toBe("failed");
          expect(json.final_output ?? "", diag).toContain(`PARENT_FAILED_${trial.index}`);
        }

        const sessionTexts = readAllFilesUnder(join(home, ".fx", "sessions"));
        for (const needle of SECRET_NEEDLES) {
          expect(result.stdout, `${diag} stdout leaked ${needle}`).not.toContain(needle);
          expect(result.stderr, `${diag} stderr leaked ${needle}`).not.toContain(needle);
          for (const entry of sessionTexts) {
            expect(entry.content, `${diag} session file ${entry.path} leaked ${needle}`).not.toContain(needle);
          }
        }
      } finally {
        const at = activeFixtures.indexOf(fixture);
        if (at >= 0) activeFixtures.splice(at, 1);
        gateway.stop();
        proxy.stop();
        cleanupIsolatedTestHome(root);
      }
    }

    expect(seenModes.size).toBe(4);
  }, 90_000);
});

function matchTraceField(tracePath: string, pattern: RegExp): string[] {
  if (!existsSync(tracePath)) return [];
  const text = readFileSync(tracePath, "utf8");
  return Array.from(text.matchAll(pattern), (match) => match[1]!);
}

function parseReapedChildIds(tracePath: string): string[] {
  return matchTraceField(tracePath, /event=slot_reaped\b[^\n]*?\bchild_id=(\S+)/g);
}

function parseAdmittedChildIds(tracePath: string): string[] {
  return matchTraceField(tracePath, /child turn admitted\b[^\n]*?\bchild_id=(\S+)/g);
}

function darwinUnjoinedStackDelta(pid: number): number | null {
  if (process.platform !== "darwin") return null;
  const out = execFileSync("vmmap", ["-summary", String(pid)], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
    timeout: 10_000,
  });
  const stack = out.match(/^Stack\s+(?!Guard)\d[^\n]*?\s(\d+)\s*$/im);
  const guard = out.match(/^Stack Guard\s+[^\n]*?\s(\d+)\s*$/im);
  if (!stack || !guard) {
    const stackLines = out.split("\n").filter((line) => /stack/i.test(line)).join("\n");
    throw new Error(`unexpected vmmap summary (stack lines:\n${stackLines}\n):\n${out.slice(0, 1200)}`);
  }
  return Number(stack[1]) - Number(guard[1]);
}

function subagentToolCalls(calls: ReadonlyArray<{ id: string; input: object }>): Response {
  return fakeGatewaySse([
    ...calls.map((call) => ({
      type: "tool-call",
      toolCallId: call.id,
      toolName: "subagent",
      input: { request: call.input },
    })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

async function runSlotReapAsk(opts: {
  prompt: string;
  expectedReaped: number;
  handler: (body: string, holdFinal: () => Response) => Response | Promise<Response>;
  releaseAll?: () => void;
  timeoutMs?: number;
}) {
  const held = heldFakeGatewayFinalText();
  let holdEntered = false;
  let resolveHold!: () => void;
  const holdReady = new Promise<void>((resolve) => {
    resolveHold = resolve;
  });
  const holdFinal = () => {
    if (!holdEntered) {
      holdEntered = true;
      resolveHold();
    }
    return held.response;
  };
  const fixture = await createFixture(
    (body) => opts.handler(body, holdFinal),
    () => {
      held.dispose();
      opts.releaseAll?.();
    },
  );
  const tracePath = join(fixture.home, ".fx", "slot-reap.log");
  const child = spawnFx(["ask", "--full-access", "--json", opts.prompt], {
    cwd: fixture.workspace,
    env: isolatedEnv(fixture, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "subagent" }),
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  child.stdout?.setEncoding("utf8");
  child.stderr?.setEncoding("utf8");
  child.stdout?.on("data", (chunk: string) => {
    stdout += chunk;
  });
  child.stderr?.on("data", (chunk: string) => {
    stderr += chunk;
  });
  const exitPromise = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolve) => {
    child.once("exit", (code, signal) => resolve({ code, signal }));
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    held.dispose();
    opts.releaseAll?.();
    if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
  }, opts.timeoutMs ?? 20_000);
  let stackDelta: number | null = null;
  try {
    await Promise.race([holdReady, exitPromise]);
    if (holdEntered && child.pid !== undefined && child.exitCode === null && child.signalCode === null) {
      const reached = await waitForCondition(
        () => parseReapedChildIds(tracePath).length >= opts.expectedReaped || child.exitCode !== null,
        2_000,
        15,
      );
      if (process.platform === "darwin" && child.exitCode === null) {
        if (reached) {
          await waitForCondition(
            () => {
              if (child.exitCode !== null) return true;
              stackDelta = darwinUnjoinedStackDelta(child.pid!);
              return stackDelta !== null && stackDelta <= 1;
            },
            3_000,
            25,
          );
        } else {
          stackDelta = darwinUnjoinedStackDelta(child.pid);
        }
      }
      held.release("SLOT_REAP_DONE");
    }
    const { code, signal } = await exitPromise;
    const reaped = parseReapedChildIds(tracePath);
    const admitted = parseAdmittedChildIds(tracePath);
    const diag =
      `code=${code} signal=${signal} timedOut=${timedOut} holdEntered=${holdEntered} ` +
      `admitted=${admitted.length} reaped=${reaped.length}/${opts.expectedReaped} ` +
      `stackDelta=${stackDelta} trace=${tracePath} stderr=${stderr.slice(0, 400)}`;
    expect(fixture.proxy.tried, diag).toEqual([]);
    expect(timedOut, diag).toBe(false);
    expect(signal, diag).toBeNull();
    expect(code, diag).toBe(0);
    expect(holdEntered, diag).toBe(true);
    expect(stderr, diag).not.toMatch(/panic:|unreachable|SIGABRT|SIGSEGV/);
    expect(parseAskJson(stdout).exit_code, diag).toBe(0);
    return { reaped, admitted, stackDelta, diag };
  } finally {
    clearTimeout(timer);
    held.dispose();
    opts.releaseAll?.();
    if (child.exitCode === null && child.signalCode === null) {
      child.kill("SIGKILL");
      await exitPromise;
    }
  }
}

describe("fx ask subagent slot reaping", () => {
  test("reaps completed slots across sequential close and message churn", async () => {
    const count = 20;
    const res = await runSlotReapAsk({
      prompt: "Run sequential close and message churn.",
      expectedReaped: count - 1,
      handler(body, holdFinal) {
        if (isChildRequest(body, "SLOT_CHURN_")) return fakeGatewayFinalText("OK");
        const reports = allReports(body).length;
        if (reports > 0 && !hasToolResultAnywhere(body, `churn_close_${reports - 1}`)) {
          return fakeGatewayToolCall(`churn_close_${reports - 1}`, "subagent", {
            request: { action: "close", agent: "w" },
          });
        }
        if (reports >= count) return holdFinal();
        if (!hasToolResultAnywhere(body, `churn_msg_${reports}`)) {
          return fakeGatewayToolCall(`churn_msg_${reports}`, "subagent", {
            request: { action: "message", agent: "w", message: `SLOT_CHURN_${reports}` },
          });
        }
        return fakeGatewayFinalText(`WAIT_CHURN_${reports}`);
      },
    });
    expect(res.admitted.length, res.diag).toBe(count);
    expect(new Set(res.admitted).size, res.diag).toBe(count);
    expect(res.reaped.length, res.diag).toBe(count - 1);
    expect(new Set(res.reaped).size, res.diag).toBe(count - 1);
    if (process.platform === "darwin") expect(res.stackDelta!, res.diag).toBeLessThanOrEqual(1);
  }, 30_000);

  test("reaps completed slots after a parallel burst with no subsequent start", async () => {
    const count = 20;
    const childHolds: Array<ReturnType<typeof heldFakeGatewayFinalText>> = [];
    let burstSent = false;
    let seenReports = 0;
    const res = await runSlotReapAsk({
      prompt: "Run a parallel subagent burst.",
      expectedReaped: count - 1,
      releaseAll() {
        for (const hold of childHolds) hold.dispose();
      },
      handler(body, holdFinal) {
        if (isChildRequest(body, "SLOT_BURST_")) {
          const hold = heldFakeGatewayFinalText();
          childHolds.push(hold);
          if (childHolds.length >= count) {
            for (const item of childHolds) item.release("BURST_OK");
          }
          return hold.response;
        }
        seenReports = allReports(body).length;
        if (seenReports >= count) return holdFinal();
        if (!burstSent) {
          burstSent = true;
          return subagentToolCalls(
            Array.from({ length: count }, (_, i) => ({
              id: `burst_msg_${i}`,
              input: { action: "message", agent: `w-${i + 1}`, message: `SLOT_BURST_${i}` },
            })),
          );
        }
        return fakeGatewayFinalText(`WAIT_BURST_${seenReports}`);
      },
    });
    expect(seenReports, res.diag).toBe(count);
    expect(res.admitted.length, res.diag).toBe(count);
    expect(new Set(res.admitted).size, res.diag).toBe(count);
    expect(res.reaped.length, res.diag).toBe(count - 1);
    expect(new Set(res.reaped).size, res.diag).toBe(count - 1);
    if (process.platform === "darwin") expect(res.stackDelta!, res.diag).toBeLessThanOrEqual(1);
  }, 30_000);

  test("reaps completed slots across a randomized mix of churn, reuse, and parallel bursts", async () => {
    const rng = mulberry32(0x5107_2ea9);
    const pool = ["a", "b", "c", "d", "e", "f"];
    const open = new Set<string>();
    const batches: Array<{ calls: Array<{ id: string; input: object }>; reports: number }> = [];
    let callSeq = 0;
    let totalStarted = 0;
    for (let step = 0; step < 24; step++) {
      const roll = rng();
      if (open.size > 0 && roll < 0.35) {
        const name = pick(rng, Array.from(open));
        batches.push({
          calls: [{ id: `fuzz_${callSeq++}`, input: { action: "close", agent: name } }],
          reports: 0,
        });
        batches.push({
          calls: [{ id: `fuzz_${callSeq++}`, input: { action: "message", agent: name, message: `SLOT_FUZZ_${totalStarted}` } }],
          reports: 1,
        });
        totalStarted += 1;
      } else if (open.size > 0 && roll < 0.7) {
        const name = pick(rng, Array.from(open));
        batches.push({
          calls: [{ id: `fuzz_${callSeq++}`, input: { action: "message", agent: name, message: `SLOT_FUZZ_${totalStarted}` } }],
          reports: 1,
        });
        totalStarted += 1;
      } else {
        const size = randInt(rng, 2, 4);
        const remaining = [...pool];
        const calls: Array<{ id: string; input: object }> = [];
        for (let k = 0; k < size; k++) {
          const idx = Math.floor(rng() * remaining.length);
          const name = remaining.splice(idx, 1)[0]!;
          open.add(name);
          calls.push({
            id: `fuzz_${callSeq++}`,
            input: { action: "message", agent: name, message: `SLOT_FUZZ_${totalStarted}` },
          });
          totalStarted += 1;
        }
        batches.push({ calls, reports: size });
      }
    }
    let nextBatch = 0;
    let expectedReports = 0;
    let lastCallId: string | null = null;
    let finalReports = 0;
    const res = await runSlotReapAsk({
      prompt: "Run randomized subagent lifecycle actions.",
      expectedReaped: totalStarted - 1,
      timeoutMs: 30_000,
      handler(body, holdFinal) {
        if (isChildRequest(body, "SLOT_FUZZ_")) return fakeGatewayFinalText("FUZZ_OK");
        const reports = allReports(body).length;
        finalReports = reports;
        const prevDone = lastCallId === null || hasToolResultAnywhere(body, lastCallId);
        if (reports < expectedReports || !prevDone) {
          return fakeGatewayFinalText(`WAIT_FUZZ_${nextBatch}_${reports}`);
        }
        if (nextBatch >= batches.length) return holdFinal();
        const batch = batches[nextBatch++]!;
        expectedReports += batch.reports;
        lastCallId = batch.calls.at(-1)!.id;
        return subagentToolCalls(batch.calls);
      },
    });
    expect(finalReports, res.diag).toBe(totalStarted);
    expect(res.admitted.length, res.diag).toBe(totalStarted);
    expect(new Set(res.admitted).size, res.diag).toBeLessThan(totalStarted);
    expect(res.reaped.length, res.diag).toBe(totalStarted - 1);
    const admittedCounts = new Map<string, number>();
    const reapedCounts = new Map<string, number>();
    for (const id of res.admitted) admittedCounts.set(id, (admittedCounts.get(id) ?? 0) + 1);
    for (const id of res.reaped) reapedCounts.set(id, (reapedCounts.get(id) ?? 0) + 1);
    let remaining = 0;
    for (const [id, started] of admittedCounts) {
      const reaped = reapedCounts.get(id) ?? 0;
      expect(reaped, `${res.diag} child_id=${id}`).toBeLessThanOrEqual(started);
      remaining += started - reaped;
    }
    expect(remaining, res.diag).toBe(1);
    if (process.platform === "darwin") expect(res.stackDelta!, res.diag).toBeLessThanOrEqual(1);
  }, 45_000);
});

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

function randInt(rng: () => number, min: number, max: number): number {
  return min + Math.floor(rng() * (max - min + 1));
}

function pick<T>(rng: () => number, items: readonly T[]): T {
  return items[Math.floor(rng() * items.length)]!;
}

function sseBody(events: object[]): string {
  return `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`;
}

function sendChaosFailure(opts: {
  server: RawChaosGateway;
  socket: Socket;
  rng: () => number;
  mode: number;
  recovers: boolean;
  apiKey: string;
  bearer: string;
}): void {
  const { server, socket, rng, mode, recovers, apiKey, bearer } = opts;
  const errorJson = JSON.stringify({
    error: {
      code: "provider_error",
      message: `upstream failed using ${apiKey} and ${bearer}`,
    },
  });
  const retryChoices = recovers
    ? (["0", "1", null, "not-a-number"] as const)
    : (["0", "1", "2", null, "not-a-number"] as const);

  if (mode === 0) {
    const status = pick(rng, [429, 500, 502, 503] as const);
    const retryAfter = pick(rng, retryChoices);
    const retryHeader = retryAfter === null ? "" : `Retry-After: ${retryAfter}\r\n`;
    const raw =
      `HTTP/1.1 ${status} Error\r\nContent-Type: application/json\r\n` +
      retryHeader +
      `Content-Length: ${Buffer.byteLength(errorJson)}\r\nConnection: close\r\n\r\n` +
      errorJson;
    server.writeFragmented(socket, raw, 1, 17, 1, 8, rng);
    return;
  }

  if (mode === 1) {
    if (randInt(rng, 0, 1) === 0) {
      server.schedule(randInt(rng, 0, 20), () => {
        if (!socket.destroyed) socket.destroy();
      });
      return;
    }
    const partial =
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" +
      `data: ${JSON.stringify({ type: "text-delta", id: "p1", delta: "partial " })}\n\n` +
      `data: ${JSON.stringify({ type: "error", error: { code: "provider_error", message: `cut ${apiKey} ${bearer}` } })}\n`;
    server.writeFragmented(socket, partial, 1, 17, 1, 8, rng, true);
    return;
  }

  if (mode === 2) {
    const variant = pick(rng, [
      "",
      `data: ${JSON.stringify({ type: "text-delta", id: "p2", delta: "truncated" })}\n\n`,
      `data: <<<not-json ${apiKey} ${bearer}>>>\n\ndata: {broken\n\n`,
    ] as const);
    const raw =
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + variant;
    server.writeFragmented(socket, raw, 1, 17, 1, 10, rng);
    return;
  }

  server.schedule(randInt(rng, 20, 120), () => {
    if (socket.destroyed || socket.writableEnded) return;
    if (randInt(rng, 0, 1) === 0) {
      socket.destroy();
      return;
    }
    const retryAfter = pick(rng, retryChoices);
    const retryHeader = retryAfter === null ? "" : `Retry-After: ${retryAfter}\r\n`;
    const raw =
      `HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n` +
      retryHeader +
      `Content-Length: ${Buffer.byteLength(errorJson)}\r\nConnection: close\r\n\r\n` +
      errorJson;
    server.writeFragmented(socket, raw, 1, 17, 1, 6, rng);
  });
}

function readAllFilesUnder(dir: string): Array<{ path: string; content: string }> {
  if (!existsSync(dir)) return [];
  const out: Array<{ path: string; content: string }> = [];
  const stack = [dir];
  while (stack.length > 0) {
    const current = stack.pop()!;
    for (const entry of readdirSync(current, { withFileTypes: true })) {
      const full = join(current, entry.name);
      if (entry.isDirectory()) {
        stack.push(full);
      } else if (entry.isFile()) {
        out.push({ path: full, content: readFileSync(full, "utf8") });
      }
    }
  }
  return out;
}

type ParsedHttpRequest = {
  method: string;
  target: string;
  body: string;
};

function tryParseHttpRequest(buf: Buffer): ParsedHttpRequest | null {
  const headerEnd = buf.indexOf("\r\n\r\n");
  if (headerEnd < 0) return null;
  const headerText = buf.subarray(0, headerEnd).toString("latin1");
  const lines = headerText.split("\r\n");
  const [method = "", target = "/"] = (lines[0] ?? "").split(" ");
  const headers = new Map<string, string>();
  for (let i = 1; i < lines.length; i += 1) {
    const line = lines[i]!;
    const colon = line.indexOf(":");
    if (colon <= 0) continue;
    headers.set(line.slice(0, colon).trim().toLowerCase(), line.slice(colon + 1).trim());
  }
  const rest = buf.subarray(headerEnd + 4);
  let rawBody: Buffer | null = null;
  const transferEncoding = (headers.get("transfer-encoding") ?? "").toLowerCase();
  if (transferEncoding.includes("chunked")) {
    rawBody = decodeChunkedBody(rest);
  } else {
    const contentLength = Number.parseInt(headers.get("content-length") ?? "0", 10);
    const needed = Number.isFinite(contentLength) && contentLength > 0 ? contentLength : 0;
    if (rest.length >= needed) rawBody = rest.subarray(0, needed);
  }
  if (rawBody === null) return null;
  let decoded = rawBody;
  if ((headers.get("content-encoding") ?? "").toLowerCase().includes("gzip") && rawBody.length > 0) {
    try {
      decoded = gunzipSync(rawBody);
    } catch {
      decoded = rawBody;
    }
  }
  return { method, target, body: decoded.toString("utf8") };
}

function decodeChunkedBody(buf: Buffer): Buffer | null {
  const parts: Buffer[] = [];
  let offset = 0;
  while (true) {
    const lineEnd = buf.indexOf("\r\n", offset);
    if (lineEnd < 0) return null;
    const sizeText = buf.subarray(offset, lineEnd).toString("latin1").split(";")[0]!.trim();
    const size = Number.parseInt(sizeText, 16);
    if (!Number.isFinite(size) || size < 0) return null;
    offset = lineEnd + 2;
    if (size === 0) {
      if (buf.length < offset + 2) return null;
      return Buffer.concat(parts);
    }
    if (buf.length < offset + size + 2) return null;
    parts.push(buf.subarray(offset, offset + size));
    offset += size + 2;
  }
}

/** Raw TCP HTTP/1.1 fake gateway for testing split frames and abrupt resets. */
class RawChaosGateway implements GatewayHandle {
  private readonly server: Server;
  private readonly sockets = new Set<Socket>();
  private readonly timers = new Set<ReturnType<typeof setTimeout>>();
  private closed = false;

  private constructor(
    server: Server,
    private readonly onChat: (body: string, socket: Socket, gateway: RawChaosGateway) => void,
  ) {
    this.server = server;
  }

  static async start(
    onChat: (body: string, socket: Socket, gateway: RawChaosGateway) => void,
  ): Promise<RawChaosGateway> {
    const server = createServer();
    const gateway = new RawChaosGateway(server, onChat);
    server.on("connection", (socket) => {
      if (gateway.closed) {
        socket.destroy();
        return;
      }
      gateway.sockets.add(socket);
      socket.on("close", () => gateway.sockets.delete(socket));
      socket.on("error", () => {});
      let chunks: Buffer[] = [];
      let handled = false;
      socket.on("data", (chunk) => {
        if (handled || gateway.closed) return;
        chunks.push(chunk);
        const parsed = tryParseHttpRequest(Buffer.concat(chunks));
        if (!parsed) return;
        handled = true;
        chunks = [];
        try {
          gateway.dispatch(parsed, socket);
        } catch {
          gateway.writeJson(socket, 500, { error: { message: "chaos handler error" } });
        }
      });
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    return gateway;
  }

  get baseUrl(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  get chatUrl(): string {
    return `${this.baseUrl}/v4/ai/language-model`;
  }

  schedule(delayMs: number, fn: () => void): void {
    if (this.closed) return;
    const timer = setTimeout(() => {
      this.timers.delete(timer);
      if (this.closed) return;
      try {
        fn();
      } catch {
        // Never throw from a server timer callback.
      }
    }, Math.max(0, delayMs));
    this.timers.add(timer);
  }

  writeJson(socket: Socket, status: number, value: unknown): void {
    if (this.closed || socket.destroyed || socket.writableEnded) return;
    const payload = JSON.stringify(value);
    socket.end(
      `HTTP/1.1 ${status} OK\r\nContent-Type: application/json\r\n` +
        `Content-Length: ${Buffer.byteLength(payload)}\r\nConnection: close\r\n\r\n` +
        payload,
    );
  }

  writeSse(socket: Socket, events: object[]): void {
    if (this.closed || socket.destroyed || socket.writableEnded) return;
    socket.end(
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n" +
        sseBody(events),
    );
  }

  writeFragmented(
    socket: Socket,
    raw: string,
    minChunk: number,
    maxChunk: number,
    minDelayMs: number,
    maxDelayMs: number,
    rng: () => number,
    destroyAtEnd = false,
  ): void {
    const buf = Buffer.from(raw, "utf8");
    let offset = 0;
    const step = () => {
      if (this.closed || socket.destroyed || socket.writableEnded) return;
      if (offset >= buf.length) {
        if (destroyAtEnd) {
          socket.destroy();
        } else {
          socket.end();
        }
        return;
      }
      const size = Math.min(buf.length - offset, randInt(rng, minChunk, maxChunk));
      const slice = buf.subarray(offset, offset + size);
      offset += size;
      socket.write(slice);
      this.schedule(randInt(rng, minDelayMs, maxDelayMs), step);
    };
    this.schedule(randInt(rng, minDelayMs, maxDelayMs), step);
  }

  private dispatch(req: ParsedHttpRequest, socket: Socket): void {
    const pathname = req.target.split("?")[0] ?? "/";
    if (req.method === "GET" && pathname === "/coding-agent/v1/models") {
      this.writeJson(socket, 200, {
        data: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      return;
    }
    if (req.method === "POST" && pathname === "/v4/ai/language-model") {
      if (req.body.includes('"permission_decision"')) {
        this.writeSse(socket, [
          {
            type: "tool-call",
            toolCallId: "permission_decision_1",
            toolName: "permission_decision",
            input: { risk: "low", decision: "clear", rationale: "test fixture" },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
        return;
      }
      this.onChat(req.body, socket, this);
      return;
    }
    if (!socket.destroyed && !socket.writableEnded) {
      socket.end("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
  }

  stop(): void {
    this.closed = true;
    for (const timer of this.timers) clearTimeout(timer);
    this.timers.clear();
    for (const socket of this.sockets) socket.destroy();
    this.sockets.clear();
    this.server.close();
    this.server.closeAllConnections?.();
  }
}
