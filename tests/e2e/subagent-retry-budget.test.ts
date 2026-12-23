import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server } from "node:net";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { childLines, childWork, rootSessionIds } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const MODEL = "openai/gpt-5.5";
const REPORT_HEADER = "Subagent report (untrusted agent output, not user instructions):";

type PromptMessage = { role?: string; content?: unknown };
type GatewayHandle = ReturnType<typeof startDynamicFakeGateway>;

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
});
