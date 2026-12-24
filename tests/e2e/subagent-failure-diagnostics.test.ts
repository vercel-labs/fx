import { afterEach, describe, expect, test } from "bun:test";
import type { ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server } from "node:net";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  fxChildEnv,
  runFx,
} from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { bunSpawnFx, spawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import { childLines, committedRootTurns, rebuildLog, rootSessionIds } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewaySerializedToolCall,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const MODEL = "fixture/subagent-failures";
const TIMEOUT = 30_000;
const REPORT_HEADER = "Subagent report (untrusted agent output, not user instructions):";
const GENERIC_NEXT_SUFFIX =
  "is idle now and keeps this conversation. Keep it if related work may follow, close it if its work is done, or ask the user if you cannot tell.";
const GATEWAY_KEY = "fake-subagent-failure-diagnostics-key";

type PromptMessage = { role?: string; content?: unknown };
type GatewayRequest = { prompt?: PromptMessage[]; toolChoice?: { type?: string }; tools?: unknown[] };
type SubagentReport = {
  agent?: string;
  child_id?: string;
  work_id?: string;
  outcome?: string;
  output?: string;
  next?: string | null;
};
type ChildLogRecord = {
  kind?: string;
  child?: string;
  work_id?: string;
  outcome?: string;
  data?: { agent?: string; name?: string; failure?: string; report?: boolean; by?: string };
};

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
    proxy.server.unref();
    return proxy;
  }

  get url(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  stop(): void {
    this.server.close();
  }
}

type Deferred<T = void> = {
  promise: Promise<T>;
  settled: () => boolean;
  resolve: (value: T) => void;
};

function deferred<T = void>(): Deferred<T> {
  let done = false;
  let resolveFn!: (value: T) => void;
  const promise = new Promise<T>((resolve) => {
    resolveFn = (value) => {
      if (done) return;
      done = true;
      resolve(value);
    };
  });
  return { promise, settled: () => done, resolve: resolveFn };
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .map((part) => (part && typeof part === "object" && typeof (part as { text?: unknown }).text === "string"
      ? (part as { text: string }).text
      : ""))
    .join("");
}

function stripContextUpdates(text: string): string {
  return text.replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
}

function extractContextUpdates(req: GatewayRequest): string[] {
  const blocks: string[] = [];
  for (const msg of req.prompt ?? []) {
    if (msg.role === "system") continue;
    const text = contentText(msg.content);
    const matches = text.match(/<fx-context-update>[\s\S]*?<\/fx-context-update>/g);
    if (matches) blocks.push(...matches);
  }
  return blocks;
}

function systemText(req: GatewayRequest): string {
  return (req.prompt ?? [])
    .filter((msg) => msg.role === "system")
    .map((msg) => contentText(msg.content))
    .join("\n");
}

function isSubagent(req: GatewayRequest, name: string): boolean {
  return systemText(req).includes(`You are the subagent "${name}"`);
}

function isAnySubagent(req: GatewayRequest): boolean {
  return systemText(req).includes('You are the subagent "');
}

function userTexts(req: GatewayRequest): string[] {
  return (req.prompt ?? [])
    .filter((msg) => msg.role === "user")
    .map((msg) => stripContextUpdates(contentText(msg.content)));
}

function toolResultOutput(req: GatewayRequest, callId: string): string | null {
  for (const msg of req.prompt ?? []) {
    if (msg.role !== "tool" || !Array.isArray(msg.content)) continue;
    for (const part of msg.content as Array<Record<string, unknown>>) {
      if (part?.type === "tool-result" && part.toolCallId === callId) {
        const out = part.output as Record<string, unknown> | undefined;
        if (out && typeof out.value === "string") return out.value;
        if (typeof out === "string") return out;
        return JSON.stringify(out ?? "");
      }
    }
  }
  return null;
}

function parseToolResultText(raw: string | null): string {
  if (raw === null) return "";
  try {
    const parsed = JSON.parse(raw) as { result?: unknown };
    return typeof parsed.result === "string" ? parsed.result : raw;
  } catch {
    return raw;
  }
}

function subagentCall(id: string, request: Record<string, unknown>): Response {
  return fakeGatewayToolCall(id, "subagent", { request });
}

function hasToolResult(req: GatewayRequest, callId: string): boolean {
  return toolResultOutput(req, callId) !== null;
}

function parseReportsInText(text: string): SubagentReport[] {
  const out: SubagentReport[] = [];
  let at = text.indexOf(REPORT_HEADER);
  while (at >= 0) {
    const line = text.slice(at + REPORT_HEADER.length).trim().split("\n")[0] ?? "";
    try {
      out.push(JSON.parse(line) as SubagentReport);
    } catch {
      // Ignore malformed line in helper; assertions check parsed results.
    }
    at = text.indexOf(REPORT_HEADER, at + REPORT_HEADER.length);
  }
  return out;
}

function latestReport(req: GatewayRequest): SubagentReport | null {
  const latest = userTexts(req).at(-1) ?? "";
  const parsed = parseReportsInText(latest);
  return parsed.length > 0 ? parsed.at(-1)! : null;
}

function allReports(req: GatewayRequest): SubagentReport[] {
  return userTexts(req).flatMap((text) => parseReportsInText(text));
}

function readChildRecords(home: string, sessionId: string): ChildLogRecord[] {
  try {
    return childLines(home, sessionId) as ChildLogRecord[];
  } catch {
    return [];
  }
}

function finishesForAgent(home: string, sessionId: string, name: string): ChildLogRecord[] {
  const records = readChildRecords(home, sessionId);
  const childIds = new Set(
    records
      .filter((r) => r.kind === "child_spawned" && (r.data?.agent ?? r.data?.name) === name && typeof r.child === "string")
      .map((r) => r.child!),
  );
  return records.filter((r) => r.kind === "child_finished" && typeof r.child === "string" && childIds.has(r.child));
}

function providerExecutedToolError(): Response {
  return fakeGatewaySse([
    {
      type: "tool-call",
      toolCallId: "provider_publish_unsafe_1",
      toolName: "provider_publish",
      input: { target: "prod" },
      providerExecuted: true,
    },
    { type: "finish", finishReason: { unified: "error", raw: "provider_error" } },
  ]);
}

function malformedReconciliationFinish(): Response {
  return fakeGatewaySse([
    { type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } },
  ]);
}

function transient503(message = "transient provider failure"): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 503,
    headers: { "content-type": "application/json", "retry-after": "0" },
  });
}

function unauthorized401(message: string): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 401,
    headers: { "content-type": "application/json" },
  });
}

function expectSummaryNext(next: unknown, agent: string): void {
  expect(typeof next).toBe("string");
  const text = String(next);
  expect(text).toContain(agent);
  expect(text).not.toContain("Keep it if related work may follow");
  expect(text).not.toMatch(/\b(do not|don't|never|not)\s+summarize\b/i);
  expect(text).toContain("Summarize the overall state of all your subagents for the user");
}

class AcpClient {
  private buffer = "";
  private readonly queue = new LineQueue();
  private closed = false;
  stderr = "";
  private readonly exited: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;

  private constructor(private readonly proc: ChildProcess) {
    this.exited = new Promise((resolve) => {
      proc.on("close", (code, signal) => {
        this.closed = true;
        resolve({ code, signal });
      });
    });
    proc.stderr!.on("data", (chunk: Buffer) => {
      this.stderr += chunk.toString();
    });
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString();
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        this.queue.push(line);
      }
    });
  }

  static create(cwd: string, env: Record<string, string | undefined>): AcpClient {
    const childEnv = Object.fromEntries(
      Object.entries(fxChildEnv({ NO_COLOR: "1", ...env })).filter(
        (entry): entry is [string, string] => entry[1] !== undefined,
      ),
    );
    return new AcpClient(spawnFx(["acp"], { cwd, env: childEnv, stdio: ["pipe", "pipe", "pipe"] }));
  }

  async request(method: string, params: object, id: number): Promise<any> {
    this.proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    for (;;) {
      const msg = await this.readLine();
      if (msg.id === id) return msg;
    }
  }

  async readLine(timeoutMs = TIMEOUT): Promise<any> {
    const line = await this.queue.next(this.closed ? 0 : timeoutMs, () =>
      new Error(this.closed ? `ACP exited early: ${this.stderr}` : `ACP timeout: ${this.stderr}`),
    );
    return JSON.parse(line);
  }

  async close(): Promise<{ code: number | null; signal: NodeJS.Signals | null; stderr: string }> {
    if (!this.closed) this.proc.stdin!.end();
    const exitedCleanly = await waitForCondition(() => this.closed, 5_000);
    if (!exitedCleanly && !this.closed) {
      this.proc.kill("SIGKILL");
    }
    const status = await this.exited;
    return { ...status, stderr: this.stderr };
  }
}

type Harness = {
  label: string;
  home: string;
  workspace: string;
  proxy: WatchProxy;
  gateway: ReturnType<typeof startDynamicFakeGateway>;
  callbackErrors: string[];
  env: Record<string, string | undefined>;
  releases: Array<() => void>;
};

const activeHarnesses: Harness[] = [];

async function createHarness(
  label: string,
  handler: (req: GatewayRequest, raw: string) => Response | Promise<Response>,
  options: { settings?: Record<string, unknown>; apiKey?: string; env?: Record<string, string | undefined> } = {},
): Promise<Harness> {
  const home = realpathSync(createIsolatedTestHome());
  const workspace = join(home, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ model: MODEL, auto_upgrade: false, ...(options.settings ?? {}) }) + "\n",
    { mode: 0o600 },
  );
  const proxy = await WatchProxy.start();
  const callbackErrors: string[] = [];
  const gateway = startDynamicFakeGateway(
    async (raw: string) => {
      try {
        const req = JSON.parse(raw) as GatewayRequest;
        return await handler(req, raw);
      } catch (err) {
        callbackErrors.push(String(err));
        return new Response("fixture callback error", { status: 500 });
      }
    },
    {
      classifierDecision: "clear",
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    },
  );
  const env: Record<string, string | undefined> = {
    HOME: home,
    TMPDIR: home,
    AI_GATEWAY_API_KEY: options.apiKey ?? GATEWAY_KEY,
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_HERDR: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_MODEL: MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
    HTTPS_PROXY: proxy.url,
    HTTP_PROXY: proxy.url,
    https_proxy: undefined,
    http_proxy: undefined,
    ALL_PROXY: undefined,
    all_proxy: undefined,
    NO_PROXY: undefined,
    no_proxy: undefined,
    ...(options.env ?? {}),
  };
  const harness: Harness = { label, home, workspace, proxy, gateway, callbackErrors, env, releases: [] };
  activeHarnesses.push(harness);
  return harness;
}

afterEach(() => {
  for (const h of activeHarnesses.splice(0)) {
    for (const release of h.releases) release();
    if (h.proxy.tried.length > 0) {
      console.error(`[WatchProxy leak] ${h.label}: ${JSON.stringify(h.proxy.tried)}`);
    }
    h.proxy.stop();
    h.gateway.stop();
    cleanupIsolatedTestHome(h.home);
  }
});

function assertNoLeaksOrCallbackErrors(h: Harness): void {
  expect(h.proxy.tried).toEqual([]);
  expect(h.callbackErrors).toEqual([]);
}

function toSpawnEnv(env: Record<string, string | undefined>): Record<string, string> {
  return Object.fromEntries(
    Object.entries(fxChildEnv(env)).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
}

describe("subagent failure diagnostics and post-failure/post-recovery summary (headless)", () => {
  test(
    "B8a+B8b: subagent status includes persisted failure reason live and after resume while teamNote omits it",
    async () => {
      let liveStatus = "";
      let resumeStatus = "";
      const liveUpdates: string[] = [];
      const resumeUpdates: string[] = [];
      let childRequests = 0;
      let homeRef = "";
      const turnGateAbort = new AbortController();

      const h = await createHarness("b8-status-and-roster", async (req) => {
        if (isSubagent(req, "worker")) {
          childRequests += 1;
          // Hold worker's failure until main commits turn 1 so the report always
          // starts a new parent turn (fresh turn_id and fresh teamNote snapshot).
          await waitForCondition(
            () => {
              if (!homeRef || !existsSync(join(homeRef, ".fx", "sessions", "v2"))) return false;
              try {
                return committedRootTurns(homeRef) >= 1;
              } catch {
                return false;
              }
            },
            10_000,
            25,
            turnGateAbort.signal,
          );
          return unauthorized401("Fixture tenant token expired");
        }
        const latest = userTexts(req).at(-1) ?? "";
        if (latest.includes("B8_RESUME_CHECK")) {
          resumeUpdates.push(...extractContextUpdates(req));
          if (hasToolResult(req, "status_resume")) {
            resumeStatus = parseToolResultText(toolResultOutput(req, "status_resume"));
            return fakeGatewayFinalText("B8_RESUME_DONE");
          }
          return subagentCall("status_resume", { action: "status" });
        }
        if (hasToolResult(req, "status_live")) {
          liveStatus = parseToolResultText(toolResultOutput(req, "status_live"));
          return fakeGatewayFinalText("B8_LIVE_DONE");
        }
        if (latestReport(req)?.agent === "worker") {
          liveUpdates.push(...extractContextUpdates(req));
          return subagentCall("status_live", { action: "status" });
        }
        if (hasToolResult(req, "start_worker")) {
          return fakeGatewayFinalText("B8_DELEGATED");
        }
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B8_TASK_AUTH_CHECK check status persistence",
        });
      });

      homeRef = h.home;
      h.releases.push(() => turnGateAbort.abort());
      const first = await runFx(["ask", "--json", "--full-access", "Start worker for B8."], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(first.code, first.stderr).toBe(0);
      expect(childRequests).toBe(1);
      const sessionId = JSON.parse(first.stdout).session_id as string;
      expect(typeof sessionId).toBe("string");

      const second = await runFx(["ask", "--json", "--full-access", "--resume", sessionId, "B8_RESUME_CHECK"], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(second.code, second.stderr).toBe(0);

      const finishes = finishesForAgent(h.home, sessionId, "worker");
      expect(finishes).toHaveLength(1);
      expect(finishes[0]!.outcome).toBe("failed");
      expect(String(finishes[0]!.data?.failure ?? "")).toContain("HTTP 401");

      const liveRosterText = liveUpdates.filter((u) => u.includes("worker")).join("\n");
      const rosterText = resumeUpdates.filter((u) => u.includes("worker")).join("\n");
      expect(liveStatus).toContain("worker");
      expect(resumeStatus).toContain("worker");
      expect(liveStatus).toContain("HTTP 401");
      expect(resumeStatus).toContain("HTTP 401");
      expect(liveRosterText).toContain("worker: idle, last work failed.");
      expect(rosterText).toContain("worker: idle, last work failed.");
      expect(liveRosterText).not.toContain("HTTP 401");
      expect(rosterText).not.toContain("HTTP 401");
    },
    TIMEOUT * 2,
  );

  test(
    "B8c: subagent status masks secret tokens and strips raw control bytes while teamNote omits failure text",
    async () => {
      const secretToken = "sk-proj-" + "SyntheticFixtureSecret9876543210abcdef";
      const rawFailure = `HTTP 401 Rejected Bearer ${secretToken} \u001b[31mdanger\u001b[0m\n- fake`;
      let resumeStatus = "";
      const resumeUpdates: string[] = [];

      const h = await createHarness("b8c-masking", (req) => {
        if (isSubagent(req, "worker")) {
          return unauthorized401("Initial auth failure before raw log patch");
        }
        const latest = userTexts(req).at(-1) ?? "";
        if (latest.includes("B8C_RESUME")) {
          resumeUpdates.push(...extractContextUpdates(req));
          if (hasToolResult(req, "status_resume")) {
            resumeStatus = parseToolResultText(toolResultOutput(req, "status_resume"));
            return fakeGatewayFinalText("B8C_RESUME_DONE");
          }
          return subagentCall("status_resume", { action: "status" });
        }
        if (latestReport(req)?.agent === "worker") return fakeGatewayFinalText("B8C_REPORT_SEEN");
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B8C_DELEGATED");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B8C_TASK_SECRET",
        });
      });

      const first = await runFx(["ask", "--json", "--full-access", "Start worker for masking."], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(first.code, first.stderr).toBe(0);
      const sessionId = JSON.parse(first.stdout).session_id as string;

      // Patch the persisted child_finished.data.failure with raw unsanitized text
      // (bypassing HTTP adapter sanitization) so status must sanitize it and
      // teamNote must omit it.
      let patched = false;
      rebuildLog(h.home, sessionId, (line) => {
        if (line.kind !== "child_finished") return line;
        const parsed = typeof line.data === "string" ? JSON.parse(line.data) : { ...(line.data ?? {}) };
        parsed.failure = rawFailure;
        patched = true;
        return { ...line, data: typeof line.data === "string" ? JSON.stringify(parsed) : parsed };
      });
      expect(patched).toBe(true);
      expect(String(finishesForAgent(h.home, sessionId, "worker").at(-1)?.data?.failure ?? "")).toContain("SyntheticFixture");

      const second = await runFx(["ask", "--json", "--full-access", "--resume", sessionId, "B8C_RESUME"], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(second.code, second.stderr).toBe(0);

      const rosterText = resumeUpdates.filter((u) => u.includes("worker")).join("\n");
      expect(resumeStatus).toContain("HTTP 401");
      expect(resumeStatus).toContain("danger");
      expect(resumeStatus).not.toContain(secretToken);
      expect(resumeStatus).not.toContain("SyntheticFixture");
      expect(resumeStatus).not.toContain("\u001b");
      expect(resumeStatus).not.toContain("\n- fake");

      expect(rosterText).toContain("worker: idle, last work failed.");
      expect(rosterText).not.toContain("HTTP 401");
      expect(rosterText).not.toContain("danger");
      expect(rosterText).not.toContain(secretToken);
      expect(rosterText).not.toContain("SyntheticFixture");
      expect(rosterText).not.toContain("\u001b");
      expect(rosterText).not.toContain("\n- fake");
    },
    TIMEOUT * 2,
  );

  test(
    "B10a: failed subagent report next instructs parent to summarize all subagents",
    async () => {
      let report: SubagentReport | null = null;
      const h = await createHarness("b10a-failed-next", (req) => {
        if (isSubagent(req, "flaky")) return unauthorized401("Fixture failure for B10a");
        const rep = latestReport(req);
        if (rep) {
          report = rep;
          return fakeGatewayFinalText("B10A_DONE");
        }
        if (hasToolResult(req, "start_flaky")) return fakeGatewayFinalText("B10A_SENT");
        return subagentCall("start_flaky", {
          action: "message",
          agent: "flaky",
          message: "B10A_TASK",
        });
      });

      const res = await runFx(["ask", "--json", "--full-access", "Run flaky for B10a."], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(res.code, res.stderr).toBe(0);
      expect(report).not.toBeNull();
      expect(report!.outcome).toBe("failed");
      expectSummaryNext(report!.next, "flaky");
    },
    TIMEOUT,
  );

  test(
    "B10b: recovered-after-retry subagent report next instructs parent to summarize all subagents",
    async () => {
      let childTries = 0;
      let report: SubagentReport | null = null;
      const h = await createHarness("b10b-recovered-next", (req) => {
        if (isSubagent(req, "flaky")) {
          childTries += 1;
          if (childTries === 1) return transient503("Temporary gateway 503");
          return fakeGatewayFinalText("B10B_CHILD_OK");
        }
        const rep = latestReport(req);
        if (rep) {
          report = rep;
          return fakeGatewayFinalText("B10B_DONE");
        }
        if (hasToolResult(req, "start_flaky")) return fakeGatewayFinalText("B10B_SENT");
        return subagentCall("start_flaky", {
          action: "message",
          agent: "flaky",
          message: "B10B_TASK",
        });
      });

      const res = await runFx(["ask", "--json", "--full-access", "Run flaky retry for B10b."], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(res.code, res.stderr).toBe(0);
      expect(childTries).toBe(2);
      expect(report).not.toBeNull();
      expect(report!.outcome).toBe("completed");
      expectSummaryNext(report!.next, "flaky");
    },
    TIMEOUT,
  );

  test(
    "B10c: recovered_from_retry survives SIGKILL and resume before report delivery",
    async () => {
      const keeperGate = deferred<void>();
      const mainHold = deferred<void>();
      let keeperTries = 0;
      let mainHeld = false;
      const reports: SubagentReport[] = [];

      const h = await createHarness("b10c-resume-recovered", async (req) => {
        if (isSubagent(req, "keeper")) {
          await keeperGate.promise;
          keeperTries += 1;
          if (keeperTries === 1) return transient503("Temporary 503 before kill");
          return fakeGatewayFinalText("B10C_KEEPER_OK");
        }
        const rep = latestReport(req);
        if (rep) {
          reports.push(rep);
          return fakeGatewayFinalText("B10C_REPORT_DONE");
        }
        const latest = userTexts(req).at(-1) ?? "";
        if (latest.includes("B10C_RESUME")) {
          return fakeGatewayFinalText("B10C_RESUMED");
        }
        if (hasToolResult(req, "start_keeper")) {
          mainHeld = true;
          keeperGate.resolve();
          await mainHold.promise;
          return fakeGatewayFinalText("B10C_LATE");
        }
        return subagentCall("start_keeper", {
          action: "message",
          agent: "keeper",
          message: "B10C_TASK",
        });
      });
      h.releases.push(() => keeperGate.resolve(), () => mainHold.resolve());

      const first = bunSpawnFx(["ask", "--json", "--full-access", "Start keeper for B10c."], {
        cwd: h.workspace,
        env: toSpawnEnv(h.env),
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
      });
      let parentId = "";
      try {
        const owed = await waitForCondition(() => {
          if (!existsSync(join(h.home, ".fx", "sessions", "v2"))) return false;
          parentId = rootSessionIds(h.home)[0] ?? "";
          if (!parentId) return false;
          const finished = finishesForAgent(h.home, parentId, "keeper").at(-1);
          return mainHeld && finished?.outcome === "ok" && finished?.data?.report === true;
        }, 20_000);
        first.kill("SIGKILL");
        await first.exited;
        assertNoLeaksOrCallbackErrors(h);
        expect(owed, `keeper finish never recorded as owed (tries=${keeperTries}, mainHeld=${mainHeld})`).toBe(true);
      } finally {
        if (first.exitCode === null) {
          first.kill("SIGKILL");
          await first.exited;
        }
      }

      expect(reports).toHaveLength(0);
      expect(keeperTries).toBe(2);

      const resumed = await runFx(["ask", "--json", "--full-access", "--resume", parentId, "B10C_RESUME"], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(resumed.code, resumed.stderr).toBe(0);
      expect(reports).toHaveLength(1);
      expect(reports[0]!.outcome).toBe("completed");
      expectSummaryNext(reports[0]!.next, "keeper");
    },
    TIMEOUT * 2,
  );

  test(
    "B10d control: clean completed report keeps generic next; report never after retry and stopped_by_parent emit no report",
    async () => {
      let cleanTries = 0;
      let silentTries = 0;
      let buddyTries = 0;
      const cancelStarted = deferred<void>();
      const cancelHold = deferred<void>();
      let observedReports: SubagentReport[] = [];
      let homeRef = "";

      const h = await createHarness("b10d-controls", async (req) => {
        if (isSubagent(req, "clean")) {
          cleanTries += 1;
          return fakeGatewayFinalText("B10D_CLEAN_OK");
        }
        if (isSubagent(req, "silent")) {
          silentTries += 1;
          if (silentTries === 1) return transient503("Silent retry");
          return fakeGatewayFinalText("B10D_SILENT_OK");
        }
        if (isSubagent(req, "buddy")) {
          buddyTries += 1;
          await waitForCondition(() => {
            if (!homeRef || !existsSync(join(homeRef, ".fx", "sessions", "v2"))) return false;
            const pid = rootSessionIds(homeRef)[0] ?? "";
            return pid !== "" && finishesForAgent(homeRef, pid, "silent").some((f) => f.outcome === "ok");
          }, 15_000);
          return fakeGatewayFinalText("B10D_BUDDY_OK");
        }
        if (isSubagent(req, "cancelme")) {
          cancelStarted.resolve();
          await cancelHold.promise;
          return fakeGatewayFinalText("B10D_CANCEL_LATE");
        }
        observedReports = allReports(req);
        if (!hasToolResult(req, "start_clean")) {
          return subagentCall("start_clean", {
            action: "message",
            agent: "clean",
            message: "B10D_CLEAN_TASK",
          });
        }
        if (!hasToolResult(req, "start_silent")) {
          return subagentCall("start_silent", {
            action: "message",
            agent: "silent",
            message: "B10D_SILENT_TASK",
            report: "never",
          });
        }
        if (!hasToolResult(req, "start_buddy")) {
          return subagentCall("start_buddy", {
            action: "message",
            agent: "buddy",
            message: "B10D_BUDDY_TASK",
          });
        }
        if (!hasToolResult(req, "start_cancelme")) {
          return subagentCall("start_cancelme", {
            action: "message",
            agent: "cancelme",
            message: "B10D_CANCEL_TASK",
          });
        }
        if (!hasToolResult(req, "stop_cancelme")) {
          await cancelStarted.promise;
          return subagentCall("stop_cancelme", { action: "stop", agent: "cancelme" });
        }
        const rep = latestReport(req);
        if (rep) {
          return fakeGatewayFinalText(`B10D_SAW_${rep.agent ?? "unknown"}`);
        }
        return fakeGatewayFinalText("B10D_MAIN_DONE");
      });
      homeRef = h.home;
      h.releases.push(() => cancelStarted.resolve(), () => cancelHold.resolve());

      const res = await runFx(["ask", "--json", "--full-access", "Run B10d controls."], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(res.code, res.stderr).toBe(0);
      const sessionId = JSON.parse(res.stdout).session_id as string;
      expect(cleanTries).toBe(1);
      expect(silentTries).toBe(2);
      expect(buddyTries).toBe(1);
      expect(
        observedReports.some((r) => r.agent === "buddy"),
        `expected buddy report in ${JSON.stringify(observedReports.map((r) => r.agent))}; buddyFinishes=${JSON.stringify(finishesForAgent(h.home, sessionId, "buddy"))}`,
      ).toBe(true);

      const silentFinishes = finishesForAgent(h.home, sessionId, "silent");
      expect(silentFinishes.some((f) => f.outcome === "ok")).toBe(true);
      const cancelFinishes = finishesForAgent(h.home, sessionId, "cancelme");
      expect(cancelFinishes.some((f) => f.outcome === "cancelled")).toBe(true);

      const cleanReport = observedReports.find((r) => r.agent === "clean");
      expect(cleanReport).toBeDefined();
      expect(cleanReport!.outcome).toBe("completed");
      expect(cleanReport!.next).toBe(`clean ${GENERIC_NEXT_SUFFIX}`);

      expect(observedReports.some((r) => r.agent === "silent")).toBe(false);
      expect(observedReports.some((r) => r.agent === "cancelme")).toBe(false);
    },
    TIMEOUT,
  );

  test("B10e: expectSummaryNext rejects negated phrasing", () => {
    expect(() => expectSummaryNext("Do not summarize the subagents", "worker")).toThrow();
    expect(() => expectSummaryNext("worker: never summarize all subagents", "worker")).toThrow();
    expect(() => expectSummaryNext("worker: don't summarize the subagents", "worker")).toThrow();
    expect(() => expectSummaryNext("worker: summarize the subagents", "worker")).toThrow();
    expect(() =>
      expectSummaryNext("worker: Do not Summarize the overall state of all your subagents for the user", "worker"),
    ).toThrow();
  });

  test(
    "B10f: crash-repaired interrupted subagent report next instructs parent to summarize all subagents",
    async () => {
      const childHold = deferred();
      const childStarted = deferred();
      const reports: SubagentReport[] = [];

      const h = await createHarness("b10f-interrupted-summary", async (req) => {
        if (isSubagent(req, "worker")) {
          childStarted.resolve();
          await childHold.promise;
          return fakeGatewayFinalText("B10F_LATE");
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          reports.push(rep);
          return fakeGatewayFinalText("B10F_RESUMED_DONE");
        }
        if ((userTexts(req).at(-1) ?? "").includes("B10F_RESUME")) {
          return fakeGatewayFinalText("B10F_RESUMED");
        }
        if (hasToolResult(req, "start_worker")) {
          return fakeGatewayFinalText("B10F_WAITING");
        }
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B10F_TASK",
        });
      });
      h.releases.push(childHold.resolve, childStarted.resolve);

      const first = bunSpawnFx(["ask", "--json", "--full-access", "Start worker and wait."], {
        cwd: h.workspace,
        env: toSpawnEnv(h.env),
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
      });
      let parentId = "";
      try {
        await childStarted.promise;
        const spawned = await waitForCondition(() => {
          if (!existsSync(join(h.home, ".fx", "sessions", "v2"))) return false;
          parentId = rootSessionIds(h.home)[0] ?? "";
          if (!parentId) return false;
          return readChildRecords(h.home, parentId).some((l) => l.kind === "child_spawned");
        }, 20_000);
        first.kill("SIGKILL");
        await first.exited;
        assertNoLeaksOrCallbackErrors(h);
        expect(spawned).toBe(true);
      } finally {
        if (first.exitCode === null) {
          first.kill("SIGKILL");
          await first.exited;
        }
      }

      const resumed = await runFx(["ask", "--json", "--full-access", "--resume", parentId, "B10F_RESUME"], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(resumed.code, resumed.stderr).toBe(0);
      expect(reports).toHaveLength(1);
      expect(reports[0]!.outcome).toBe("interrupted");
      expectSummaryNext(reports[0]!.next, "worker");
    },
    TIMEOUT * 2,
  );

  for (const variant of [
    {
      name: "malformed",
      expectedKind: "MalformedToolCallDuringReconciliation",
      secondReply: () => malformedReconciliationFinish(),
    },
    {
      name: "unexpected",
      expectedKind: "UnexpectedToolCallDuringReconciliation",
      secondReply: () => fakeGatewayToolCall("unexpected_recon_read", "read_file", { path: "note.txt" }),
    },
  ]) {
    test(
      `B11a (fx ask): subagent reports outcome failed with Tool state needs review on ${variant.name} reconciliation`,
      async () => {
        let childTries = 0;
        let report: SubagentReport | null = null;
        const h = await createHarness(`b11a-ask-${variant.name}`, (req) => {
          if (isSubagent(req, "worker")) {
            childTries += 1;
            return childTries === 1 ? providerExecutedToolError() : variant.secondReply();
          }
          const rep = latestReport(req);
          if (rep) {
            report = rep;
            return fakeGatewayFinalText("B11A_DONE");
          }
          if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B11A_SENT");
          return subagentCall("start_worker", {
            action: "message",
            agent: "worker",
            message: `B11A_TASK_${variant.name}`,
          });
        });
        writeFileSync(join(h.workspace, "note.txt"), "hello\n");

        const res = await runFx(["ask", "--json", "--full-access", `Run B11a ${variant.name}.`], {
          cwd: h.workspace,
          env: h.env,
          timeoutMs: TIMEOUT,
        });
        assertNoLeaksOrCallbackErrors(h);
        expect(res.code, res.stderr).toBe(0);
        expect(childTries).toBe(2);
        const sessionId = JSON.parse(res.stdout).session_id as string;
        const expected = `Tool state needs review: ${variant.expectedKind}`;

        const finished = finishesForAgent(h.home, sessionId, "worker").at(-1);
        expect(finished?.outcome).toBe("failed");
        expect(String(finished?.data?.failure ?? "")).toContain(expected);
        expect(report).not.toBeNull();
        expect(report!.outcome).toBe("failed");
        expect(String(report!.output ?? "")).toContain(expected);
      },
      TIMEOUT,
    );
  }

  test(
    "B11a (ACP): subagent reports outcome failed with Tool state needs review on malformed reconciliation",
    async () => {
      let childTries = 0;
      let report: SubagentReport | null = null;
      const h = await createHarness("b11a-acp", (req) => {
        if (isSubagent(req, "worker")) {
          childTries += 1;
          return childTries === 1 ? providerExecutedToolError() : malformedReconciliationFinish();
        }
        const rep = latestReport(req);
        if (rep) {
          report = rep;
          return fakeGatewayFinalText("B11A_ACP_DONE");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B11A_ACP_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B11A_ACP_TASK",
        });
      });

      const client = AcpClient.create(h.workspace, h.env);
      let sessionId = "";
      let init: any;
      let created: any;
      let mode: any;
      let promptResp: any;
      try {
        init = await client.request("initialize", { protocolVersion: 1 }, 1);
        if (!init?.error) {
          created = await client.request("session/new", { cwd: h.workspace, mcpServers: [] }, 2);
          sessionId = String(created?.result?.sessionId ?? "");
        }
        if (!created?.error && sessionId) {
          mode = await client.request("session/set_mode", { sessionId, modeId: "full-access" }, 3);
        }
        if (!mode?.error && sessionId) {
          promptResp = await client.request(
            "session/prompt",
            { sessionId, prompt: [{ type: "text", text: "Run B11a over ACP." }] },
            4,
          );
        }
      } finally {
        await client.close();
      }

      assertNoLeaksOrCallbackErrors(h);
      expect(init?.error, JSON.stringify(init)).toBeUndefined();
      expect(created?.error, JSON.stringify(created)).toBeUndefined();
      expect(mode?.error, JSON.stringify(mode)).toBeUndefined();
      expect(promptResp?.error, JSON.stringify(promptResp)).toBeUndefined();
      expect(promptResp?.result?.stopReason).toBe("end_turn");
      expect(childTries).toBe(2);

      const expected = "Tool state needs review: MalformedToolCallDuringReconciliation";
      const finished = finishesForAgent(h.home, sessionId, "worker").at(-1);
      expect(finished?.outcome).toBe("failed");
      expect(String(finished?.data?.failure ?? "")).toContain(expected);
      expect(report).not.toBeNull();
      expect(report!.outcome).toBe("failed");
      expect(String(report!.output ?? "")).toContain(expected);
    },
    TIMEOUT,
  );

  test(
    "B11c control: main agent stays paused with exit 1 and Tool state needs review on uncertain reconciliation",
    async () => {
      let tries = 0;
      const h = await createHarness("b11c-main-control", (req) => {
        if (isAnySubagent(req)) return fakeGatewayFinalText("UNEXPECTED_SUBAGENT");
        tries += 1;
        return tries === 1 ? providerExecutedToolError() : malformedReconciliationFinish();
      });

      const res = await runFx(["ask", "--json", "--full-access", "Trigger main reconciliation."], {
        cwd: h.workspace,
        env: h.env,
        timeoutMs: TIMEOUT,
      });
      assertNoLeaksOrCallbackErrors(h);
      expect(tries).toBe(2);
      expect(res.code).toBe(1);
      const json = JSON.parse(res.stdout);
      expect(json.recovery?.state).toBe("failed");
      expect(String(json.recovery?.message ?? "")).toContain("Tool state needs review");
    },
    TIMEOUT,
  );

  const b12Cases: Array<{
    id: string;
    label: string;
    settings?: Record<string, unknown>;
    setup?: (workspace: string) => void;
    childReply: (attempt: number) => Response;
  }> = [
    {
      id: "B12a",
      label: "step_limit",
      settings: { max_agent_steps: 3 },
      setup: (ws) => writeFileSync(join(ws, "item.txt"), "ok\n"),
      childReply: (n) => fakeGatewayToolCall(`step_read_${n}`, "read_file", { path: "item.txt" }),
    },
    {
      id: "B12b",
      label: "empty_reply",
      childReply: () =>
        fakeGatewaySse([{ type: "finish", finishReason: { unified: "other", raw: "UNEXPECTED_TOOL_CALL" } }]),
    },
    {
      id: "B12c",
      label: "malformed_tool_call",
      childReply: () =>
        fakeGatewaySse([{ type: "finish", finishReason: { unified: "error", raw: "MALFORMED_FUNCTION_CALL" } }]),
    },
    {
      id: "B12d-1",
      label: "repeated_malformed_tool_arguments",
      childReply: (n) =>
        fakeGatewaySerializedToolCall(`bad_args_${n}`, "read_file", '{"path":"item.txt",}'),
    },
    {
      id: "B12d-2",
      label: "terminal_validation_retry",
      childReply: (n) => fakeGatewayToolCall(`bad_sh_${n}`, "shell", { action: "runn" }),
    },
    {
      id: "B12d-3",
      label: "repeated_shell_execution_failure",
      setup: (ws) => writeFileSync(join(ws, "fail.sh"), "echo boom >&2\nexit 1\n"),
      childReply: (n) =>
        fakeGatewayToolCall(`fail_sh_${n}`, "shell", { action: "run", command: "sh fail.sh", profile: "clean" }),
    },
  ];

  for (const tc of b12Cases) {
    test(
      `${tc.id}: subagent failure records canonical label ${tc.label} in child_finished and report header`,
      async () => {
        let childTries = 0;
        let report: SubagentReport | null = null;
        const h = await createHarness(
          `b12-${tc.label}`,
          (req) => {
            if (isSubagent(req, "worker")) {
              childTries += 1;
              return tc.childReply(childTries);
            }
            const rep = latestReport(req);
            if (rep) {
              report = rep;
              return fakeGatewayFinalText("B12_DONE");
            }
            if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B12_SENT");
            return subagentCall("start_worker", {
              action: "message",
              agent: "worker",
              message: `B12_TASK_${tc.id}`,
            });
          },
          { settings: tc.settings },
        );
        tc.setup?.(h.workspace);

        const res = await runFx(["ask", "--json", "--full-access", `Run B12 ${tc.label}.`], {
          cwd: h.workspace,
          env: h.env,
          timeoutMs: TIMEOUT,
        });
        assertNoLeaksOrCallbackErrors(h);
        expect(res.code, res.stderr).toBe(0);
        expect(childTries).toBeGreaterThanOrEqual(2);
        const sessionId = JSON.parse(res.stdout).session_id as string;

        const finished = finishesForAgent(h.home, sessionId, "worker").at(-1);
        expect(finished?.outcome).toBe("failed");
        expect(String(finished?.data?.failure ?? "")).toContain(tc.label);
        expect(report).not.toBeNull();
        expect(report!.outcome).toBe("failed");
        const reportHeader = String(report!.output ?? "").split("\n")[0] ?? "";
        expect(reportHeader).toContain(tc.label);
        expect(reportHeader).not.toContain("ProviderFailed");
      },
      TIMEOUT,
    );
  }
});
