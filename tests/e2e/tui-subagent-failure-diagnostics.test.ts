import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server } from "node:net";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { childLines, rootSessionIds } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  hasEmptyComposer,
  startDynamicFakeGateway,
  tmuxAvailable,
  TmuxSession,
  turnSettled,
} from "./tmux-helpers";

const MODEL = "fixture/tui-subagent-failures";
const TIMEOUT = 30_000;
const LIST_HINT = "enter switch";
const REPORT_HEADER = "Subagent report (untrusted agent output, not user instructions):";
const GATEWAY_KEY = "fake-tui-subagent-failures-key";

type PromptMessage = { role?: string; content?: unknown };
type GatewayRequest = { prompt?: PromptMessage[] };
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

type Deferred = { promise: Promise<void>; resolve: () => void };

function deferred(): Deferred {
  let done = false;
  let resolveFn!: () => void;
  const promise = new Promise<void>((resolve) => {
    resolveFn = () => {
      if (done) return;
      done = true;
      resolve();
    };
  });
  return { promise, resolve: resolveFn };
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

function systemText(req: GatewayRequest): string {
  return (req.prompt ?? [])
    .filter((msg) => msg.role === "system")
    .map((msg) => contentText(msg.content))
    .join("\n");
}

function isSubagent(req: GatewayRequest, name: string): boolean {
  return systemText(req).includes(`You are the subagent "${name}"`);
}

function userTexts(req: GatewayRequest): string[] {
  return (req.prompt ?? [])
    .filter((msg) => msg.role === "user")
    .map((msg) => stripContextUpdates(contentText(msg.content)));
}

function toolResultOutput(req: GatewayRequest, callId: string): unknown {
  for (const msg of req.prompt ?? []) {
    if (msg.role !== "tool" || !Array.isArray(msg.content)) continue;
    for (const part of msg.content as Array<Record<string, unknown>>) {
      if (part?.type === "tool-result" && part.toolCallId === callId) return part.output;
    }
  }
  return undefined;
}

function hasToolResult(req: GatewayRequest, callId: string): boolean {
  return toolResultOutput(req, callId) !== undefined;
}

function subagentCall(id: string, request: Record<string, unknown>): Response {
  return fakeGatewayToolCall(id, "subagent", { request });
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
  const parsed = parseReportsInText(userTexts(req).at(-1) ?? "");
  return parsed.length > 0 ? parsed.at(-1)! : null;
}

function unauthorized401(message: string): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 401,
    headers: { "content-type": "application/json" },
  });
}

function providerExecutedToolError(): Response {
  return fakeGatewaySse([
    {
      type: "tool-call",
      toolCallId: "provider_publish_unsafe_tui_1",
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

function allRootChildRecords(home: string): ChildLogRecord[] {
  const sessionsDir = join(home, ".fx", "sessions", "v2");
  if (!existsSync(sessionsDir)) return [];
  const rootId = rootSessionIds(home)[0];
  if (!rootId) return [];
  try {
    return childLines(home, rootId) as ChildLogRecord[];
  } catch {
    return [];
  }
}

function finishesForAgent(home: string, name: string): ChildLogRecord[] {
  const records = allRootChildRecords(home);
  const childIds = new Set(
    records
      .filter((r) => r.kind === "child_spawned" && (r.data?.agent ?? r.data?.name) === name && typeof r.child === "string")
      .map((r) => r.child!),
  );
  return records.filter((r) => r.kind === "child_finished" && typeof r.child === "string" && childIds.has(r.child));
}

function agentRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const match = /^ {2}(?:(main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(plain);
    if (match) rows.push({ name: (match[1] ?? match[2])!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

async function openAgentList(session: TmuxSession): Promise<void> {
  await session.sendKeys("C-x");
  await session.waitForPane((pane) => pane.includes(LIST_HINT), 10_000);
}

async function showAgent(session: TmuxSession, targetName: string, expectedFooterOrText: string): Promise<void> {
  await openAgentList(session);
  for (let step = 0; step < 8; step += 1) {
    const escapes = await session.capturePaneEscapes();
    const rows = agentRows(escapes);
    const target = rows.findIndex((r) => r.name === targetName);
    const selected = rows.findIndex((r) => r.selected);
    if (target !== -1 && target === selected) break;
    const beforePlain = escapes.replace(/\x1b\[[0-9;]*m/g, "");
    await session.sendKeys(target !== -1 && selected !== -1 && target < selected ? "Up" : "Down");
    await session.waitForPane((pane) => pane !== beforePlain || pane.includes(expectedFooterOrText), 3_000);
  }
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes(expectedFooterOrText), 10_000);
}

async function quitCleanly(session: TmuxSession): Promise<void> {
  await session.sendText("/quit");
  await session.waitForSessionEnd(10_000);
}

type TuiHarness = {
  label: string;
  home: string;
  workspace: string;
  stderrPath: string;
  proxy: WatchProxy;
  gateway: ReturnType<typeof startDynamicFakeGateway>;
  session: TmuxSession;
  callbackErrors: string[];
  releases: Array<() => void>;
};

const activeHarnesses: TuiHarness[] = [];

async function createTuiHarness(
  label: string,
  handler: (req: GatewayRequest) => Response | Promise<Response>,
  options?: { traceHost?: boolean },
): Promise<TuiHarness> {
  const home = realpathSync(createIsolatedTestHome());
  const workspace = join(home, "workspace");
  const stderrPath = join(home, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: MODEL, auto_upgrade: false }) + "\n", {
    mode: 0o600,
  });
  writeFileSync(stderrPath, "");

  const proxy = await WatchProxy.start();
  const callbackErrors: string[] = [];
  const gateway = startDynamicFakeGateway(
    async (raw: string) => {
      try {
        return await handler(JSON.parse(raw) as GatewayRequest);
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

  const session = await TmuxSession.create({
    cwd: workspace,
    stderrPath,
    width: 120,
    height: 40,
    env: {
      HOME: home,
      TMPDIR: home,
      AI_GATEWAY_API_KEY: GATEWAY_KEY,
      VERCEL_OIDC_TOKEN: undefined,
      VERCEL_TOKEN: undefined,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_HERDR: "0",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_PERMISSION_MODE: "full-access",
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
      ...(options?.traceHost
        ? { FX_TRACE: "1", FX_TRACE_SCOPES: "host", FX_TRACE_LOG: join(home, "trace.log") }
        : {}),
    },
  });
  await session.waitForComposer(TIMEOUT);

  const harness: TuiHarness = {
    label,
    home,
    workspace,
    stderrPath,
    proxy,
    gateway,
    session,
    callbackErrors,
    releases: [],
  };
  activeHarnesses.push(harness);
  return harness;
}

afterEach(async () => {
  for (const h of activeHarnesses.splice(0)) {
    for (const release of h.releases) release();
    try {
      await h.session.kill();
    } catch {
      // Session already exited.
    }
    if (h.proxy.tried.length > 0) {
      console.error(`[WatchProxy leak] ${h.label}: ${JSON.stringify(h.proxy.tried)}`);
    }
    h.proxy.stop();
    h.gateway.stop();
    cleanupIsolatedTestHome(h.home);
  }
});

function assertNoLeaksOrCallbackErrors(h: TuiHarness): void {
  expect(h.proxy.tried).toEqual([]);
  expect(h.callbackErrors).toEqual([]);
}

describe.skipIf(!tmuxAvailable())("subagent failure diagnostics (TUI)", () => {
  test(
    "B9a: TUI user-initiated subagent HTTP 401 records failure in child_finished, report, and parent row",
    async () => {
      let failedReport: SubagentReport | null = null;
      let mainReportCount = 0;

      const h = await createTuiHarness("b9a-user-auth", (req) => {
        if (isSubagent(req, "worker")) {
          const latest = userTexts(req).at(-1) ?? "";
          if (latest.includes("B9A_USER_DIRECT_TURN")) {
            return unauthorized401("Direct user turn unauthorized fixture");
          }
          return fakeGatewayFinalText("B9A_WORKER_INIT_OK");
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          mainReportCount += 1;
          if (rep.outcome === "failed") {
            failedReport = rep;
            return fakeGatewayFinalText("B9A_MAIN_SAW_FAIL");
          }
          return fakeGatewayFinalText("B9A_MAIN_READY");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B9A_MAIN_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B9A_INIT_TASK",
        });
      });

      await h.session.sendText("B9A_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B9A_MAIN_READY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "worker", "B9A_WORKER_INIT_OK");
      await h.session.waitForComposer(TIMEOUT);
      await h.session.sendText("B9A_USER_DIRECT_TURN");

      const finishedRecorded = await waitForCondition(
        () => finishesForAgent(h.home, "worker").some((f) => f.work_id?.startsWith("fxuser:")),
        TIMEOUT,
      );
      await waitForCondition(() => mainReportCount >= 2, TIMEOUT);

      await showAgent(h.session, "main", "B9A_MAIN_READY");
      await h.session.waitForPane(
        (pane) => pane.includes("B9A_MAIN_SAW_FAIL") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const scrollback = (await h.session.captureFullScrollback()).replace(/\s+/g, " ");
      const stderr = readFileSync(h.stderrPath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");
      expect(finishedRecorded).toBe(true);

      const finishes = finishesForAgent(h.home, "worker");
      expect(finishes).toHaveLength(2);
      expect(finishes[0]?.outcome).toBe("ok");
      const userFinish = finishes[1];
      expect(userFinish?.work_id?.startsWith("fxuser:")).toBe(true);
      expect(userFinish?.data?.by).toBe("user");
      expect(userFinish?.outcome).toBe("failed");
      expect(String(userFinish?.data?.failure ?? "")).toContain("HTTP 401");
      expect(failedReport).not.toBeNull();
      expect(String(failedReport!.output ?? "")).toContain("HTTP 401");
      expect(String(failedReport!.output ?? "")).not.toContain("failure reason unavailable");
      expect(scrollback).toMatch(/worker failed · .{0,100}HTTP 401/);
      expect(scrollback).not.toContain("failure reason unavailable");
    },
    TIMEOUT * 3,
  );

  test(
    "B9b: TUI child-initiated subagent HTTP 401 records failure in child_finished, report, and parent row",
    async () => {
      const gcGate = deferred();
      const gcAsked = deferred();
      let failedReport: SubagentReport | null = null;
      let workerStartedGc = false;

      const h = await createTuiHarness("b9b-child-wake-auth", async (req) => {
        if (isSubagent(req, "grandchild")) {
          gcAsked.resolve();
          await gcGate.promise;
          return fakeGatewayFinalText("B9B_GC_DONE");
        }
        if (isSubagent(req, "worker")) {
          const latest = userTexts(req).at(-1) ?? "";
          if (latest.includes("B9B_GC_DONE")) {
            return unauthorized401("Child wake turn unauthorized fixture");
          }
          if (!workerStartedGc) {
            workerStartedGc = true;
            return subagentCall("start_gc", {
              action: "message",
              agent: "grandchild",
              message: "B9B_GC_TASK",
              report: "final",
            });
          }
          return fakeGatewayFinalText("B9B_WORKER_IDLE");
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          if (rep.outcome === "failed") {
            failedReport = rep;
            return fakeGatewayFinalText("B9B_MAIN_SAW_FAIL");
          }
          return fakeGatewayFinalText("B9B_MAIN_IDLE");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B9B_MAIN_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B9B_WORKER_TASK",
          report: "every_turn",
        });
      });
      h.releases.push(() => gcGate.resolve(), () => gcAsked.resolve());

      await h.session.sendText("B9B_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B9B_MAIN_IDLE") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      await gcAsked.promise;
      gcGate.resolve();

      await h.session.waitForPane(
        (pane) => pane.includes("B9B_MAIN_SAW_FAIL") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const scrollback = (await h.session.captureFullScrollback()).replace(/\s+/g, " ");
      const stderr = readFileSync(h.stderrPath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");

      const finishes = finishesForAgent(h.home, "worker");
      expect(finishes).toHaveLength(2);
      expect(finishes[0]?.outcome).toBe("ok");
      const failedFinish = finishes[1];
      expect(failedFinish?.data?.by).toBe("child");
      expect(failedFinish?.outcome).toBe("failed");
      expect(String(failedFinish?.data?.failure ?? "")).toContain("HTTP 401");
      expect(failedReport).not.toBeNull();
      expect(String(failedReport!.output ?? "")).toContain("HTTP 401");
      expect(String(failedReport!.output ?? "")).not.toContain("failure reason unavailable");
      expect(scrollback).toMatch(/worker failed · .{0,100}HTTP 401/);
      expect(scrollback).not.toContain("failure reason unavailable");
    },
    TIMEOUT * 3,
  );

  test(
    "B9c control: subsequent clean user-initiated turn does not leak a prior turn failure",
    async () => {
      let workerCalls = 0;
      const reports: SubagentReport[] = [];

      const h = await createTuiHarness("b9c-clear-stale-failure", (req) => {
        if (isSubagent(req, "worker")) {
          const latest = userTexts(req).at(-1) ?? "";
          workerCalls += 1;
          if (latest.includes("B9C_USER_OK")) return fakeGatewayFinalText("B9C_CLEAN_REPLY");
          return unauthorized401("Initial delegated 401 fixture");
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          reports.push(rep);
          if (rep.outcome === "failed") return fakeGatewayFinalText("B9C_MAIN_SAW_FAIL");
          return fakeGatewayFinalText("B9C_MAIN_SAW_OK");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B9C_MAIN_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B9C_FAIL_FIRST",
          report: "every_turn",
        });
      });

      await h.session.sendText("B9C_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B9C_MAIN_SAW_FAIL") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "worker", "401");
      await h.session.waitForComposer(TIMEOUT);
      await h.session.sendText("B9C_USER_OK");
      await h.session.waitForPane(
        (pane) => pane.includes("B9C_CLEAN_REPLY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "main", "B9C_MAIN_SAW_FAIL");
      await h.session.waitForPane(
        (pane) => pane.includes("B9C_MAIN_SAW_OK") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const stderr = readFileSync(h.stderrPath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");
      expect(workerCalls).toBe(2);

      const finishes = finishesForAgent(h.home, "worker");
      expect(finishes).toHaveLength(2);
      expect(finishes[0]!.outcome).toBe("failed");
      expect(String(finishes[0]!.data?.failure ?? "")).toContain("401");
      expect(finishes[1]!.outcome).toBe("ok");
      expect(finishes[1]!.data?.failure).toBeUndefined();

      const okReport = reports.find((r) => r.outcome === "completed");
      expect(okReport).toBeDefined();
      expect(String(okReport!.output ?? "")).toContain("B9C_CLEAN_REPLY");
      expect(String(okReport!.output ?? "")).not.toContain("401");
      expect(String(okReport!.output ?? "")).not.toContain("Initial delegated");
    },
    TIMEOUT * 3,
  );

  test(
    "B11b: TUI subagent reports outcome failed with Tool state needs review on malformed reconciliation",
    async () => {
      let childTries = 0;
      let report: SubagentReport | null = null;

      const h = await createTuiHarness("b11b-tui-reconciliation", (req) => {
        if (isSubagent(req, "worker")) {
          childTries += 1;
          return childTries === 1 ? providerExecutedToolError() : malformedReconciliationFinish();
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          report = rep;
          return fakeGatewayFinalText("B11B_MAIN_DONE");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B11B_MAIN_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B11B_TASK",
        });
      });

      await h.session.sendText("B11B_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B11B_MAIN_DONE") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const stderr = readFileSync(h.stderrPath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");
      expect(childTries).toBe(2);

      const expected = "Tool state needs review: MalformedToolCallDuringReconciliation";
      const finished = finishesForAgent(h.home, "worker").at(-1);
      expect(finished?.outcome).toBe("failed");
      expect(String(finished?.data?.failure ?? "")).toContain(expected);
      expect(report).not.toBeNull();
      expect(report!.outcome).toBe("failed");
      expect(String(report!.output ?? "")).toContain(expected);
    },
    TIMEOUT * 3,
  );

  test(
    "B9d: terminal user turn 1 401 followed by queued turn 2 reusing child_run settles 401 without leaking it",
    async () => {
      const gcStarted = deferred();
      const gcGate = deferred();
      const turn1Started = deferred();
      const turn1Gate = deferred();
      let turn1Returned401 = false;
      let statusText = "";
      const reports: SubagentReport[] = [];

      const h = await createTuiHarness(
        "b9d-user-401-then-ok-reuse",
        async (req) => {
          if (isSubagent(req, "grandchild")) {
            gcStarted.resolve();
            await gcGate.promise;
            return fakeGatewayFinalText("B9D_GC_DONE");
          }
          if (isSubagent(req, "worker")) {
            const latest = userTexts(req).at(-1) ?? "";
            if (latest.includes("B9D_GC_DONE")) {
              return fakeGatewayFinalText("B9D_TURN2_OK_REPLY");
            }
            if (latest.includes("B9D_USER_FAIL_1")) {
              turn1Started.resolve();
              await turn1Gate.promise;
              turn1Returned401 = true;
              return unauthorized401("B9D turn 1 unauthorized fixture");
            }
            if (!hasToolResult(req, "start_gc")) {
              return subagentCall("start_gc", {
                action: "message",
                agent: "grandchild",
                message: "B9D_GC_TASK",
                report: "final",
              });
            }
            return fakeGatewayFinalText("B9D_INIT_OK");
          }
          if (hasToolResult(req, "b9d_status")) {
            statusText = JSON.stringify(toolResultOutput(req, "b9d_status") ?? "");
            return fakeGatewayFinalText("B9D_MAIN_DONE");
          }
          for (const rep of userTexts(req).flatMap((text) => parseReportsInText(text))) {
            if (rep.agent === "worker" && !reports.some((seen) => seen.work_id === rep.work_id)) {
              reports.push(rep);
            }
          }
          const rep = latestReport(req);
          if (rep?.agent === "worker") {
            if (rep.outcome === "failed") return fakeGatewayFinalText("B9D_MAIN_SAW_FAIL");
            if (String(rep.output ?? "").includes("B9D_TURN2_OK_REPLY")) {
              return subagentCall("b9d_status", { action: "status", agent: "worker" });
            }
            return fakeGatewayFinalText("B9D_MAIN_READY");
          }
          if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B9D_MAIN_SENT");
          return subagentCall("start_worker", {
            action: "message",
            agent: "worker",
            message: "B9D_INIT_TASK",
            report: "every_turn",
          });
        },
        { traceHost: true },
      );
      const tracePath = join(h.home, "trace.log");
      h.releases.push(gcStarted.resolve, gcGate.resolve, turn1Started.resolve, turn1Gate.resolve);

      await h.session.sendText("B9D_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B9D_MAIN_READY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      await gcStarted.promise;

      await showAgent(h.session, "worker", "B9D_INIT_OK");
      await h.session.waitForComposer(TIMEOUT);
      await h.session.sendText("B9D_USER_FAIL_1");
      await turn1Started.promise;

      // Deliver grandchild's report while user turn 1 is in flight: unlike plain
      // Enter (which interrupts the in-flight model request via steering before
      // HTTP 401 arrives), postMail queues turn 2 without cancelling turn 1, so
      // turn 1 fails with 401 and noteChildTurnBegun runs on the same ChildRun
      // (own_turn_admitted === 1) to settle turn 1 before opening turn 2.
      gcGate.resolve();
      const mailQueued = await waitForCondition(() => {
        if (!existsSync(tracePath)) return false;
        return readFileSync(tracePath, "utf8").split("\n").filter((line) => line.includes("child_delivery_posted")).length >= 2;
      }, TIMEOUT);
      turn1Gate.resolve();
      assertNoLeaksOrCallbackErrors(h);
      expect(mailQueued).toBe(true);

      await h.session.waitForPane(
        (pane) => pane.includes("B9D_TURN2_OK_REPLY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "main", "B9D_MAIN_READY");
      await h.session.waitForPane(
        (pane) => pane.includes("B9D_MAIN_DONE") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const stderr = readFileSync(h.stderrPath, "utf8");
      const trace = readFileSync(tracePath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");
      expect(turn1Returned401).toBe(true);
      const admittedCount = trace.split("\n").filter((line) => line.includes("own_turn_admitted")).length;
      expect(admittedCount).toBe(1);

      // Turn 1's 401 is settled before turn 2 opens on the same child_run (no
      // second own_turn_admitted), and turn 2's finish has no stale 401 failure.
      const finishes = finishesForAgent(h.home, "worker");
      expect(finishes).toHaveLength(3);
      expect(finishes[1]?.data?.by).toBe("user");
      expect(finishes[1]?.outcome).toBe("failed");
      expect(String(finishes[1]?.data?.failure ?? "")).toContain("HTTP 401");
      expect(finishes[2]?.data?.by).toBe("child");
      expect(finishes[2]?.outcome).toBe("ok");
      expect(finishes[2]?.data?.failure).toBeUndefined();

      const failedReport = reports.find((r) => r.outcome === "failed");
      expect(failedReport).toBeDefined();
      expect(String(failedReport!.output ?? "")).toContain("HTTP 401");
      const okReport = reports.find((r) => String(r.output ?? "").includes("B9D_TURN2_OK_REPLY"));
      expect(okReport).toBeDefined();
      expect(okReport!.outcome).toBe("completed");
      expect(String(okReport!.output ?? "")).not.toContain("401");
      expect(String(okReport!.output ?? "")).not.toContain("turn 1 unauthorized");
      expect(statusText).toContain("last work completed");
      expect(statusText).not.toContain("401");
      expect(statusText).not.toContain("turn 1 unauthorized");
    },
    TIMEOUT * 3,
  );

  test(
    "B9d-seq: sequential user turn 1 401 followed by user turn 2 ok records failed then clean ok",
    async () => {
      let statusText = "";
      const reports: SubagentReport[] = [];

      const h = await createTuiHarness("b9d-user-401-then-ok-seq", (req) => {
        if (isSubagent(req, "worker")) {
          const latest = userTexts(req).at(-1) ?? "";
          if (latest.includes("B9DS_USER_OK_2")) {
            return fakeGatewayFinalText("B9DS_USER_OK_2_REPLY");
          }
          if (latest.includes("B9DS_USER_FAIL_1")) {
            return unauthorized401("B9DS turn 1 unauthorized fixture");
          }
          return fakeGatewayFinalText("B9DS_INIT_OK");
        }
        if (hasToolResult(req, "b9ds_status")) {
          statusText = JSON.stringify(toolResultOutput(req, "b9ds_status") ?? "");
          return fakeGatewayFinalText("B9DS_MAIN_DONE");
        }
        const latest = userTexts(req).at(-1) ?? "";
        for (const rep of parseReportsInText(latest)) {
          if (rep.agent === "worker") reports.push(rep);
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          if (rep.outcome === "failed") return fakeGatewayFinalText("B9DS_MAIN_SAW_FAIL");
          if (String(rep.output ?? "").includes("B9DS_USER_OK_2_REPLY")) {
            return subagentCall("b9ds_status", { action: "status", agent: "worker" });
          }
          return fakeGatewayFinalText("B9DS_MAIN_READY");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B9DS_MAIN_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B9DS_INIT_TASK",
          report: "every_turn",
        });
      });

      await h.session.sendText("B9DS_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B9DS_MAIN_READY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "worker", "B9DS_INIT_OK");
      await h.session.waitForComposer(TIMEOUT);
      await h.session.sendText("B9DS_USER_FAIL_1");
      const failedRecorded = await waitForCondition(
        () => finishesForAgent(h.home, "worker").length >= 2,
        TIMEOUT,
      );
      assertNoLeaksOrCallbackErrors(h);
      expect(failedRecorded).toBe(true);

      await h.session.waitForComposer(TIMEOUT);
      await h.session.sendText("B9DS_USER_OK_2");
      await h.session.waitForPane(
        (pane) => pane.includes("B9DS_USER_OK_2_REPLY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "main", "B9DS_MAIN_READY");
      await h.session.waitForPane(
        (pane) => pane.includes("B9DS_MAIN_DONE") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const stderr = readFileSync(h.stderrPath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");
      const finishes = finishesForAgent(h.home, "worker");
      expect(finishes).toHaveLength(3);
      expect(finishes[1]?.data?.by).toBe("user");
      expect(finishes[1]?.outcome).toBe("failed");
      expect(String(finishes[1]?.data?.failure ?? "")).toContain("HTTP 401");
      expect(finishes[2]?.data?.by).toBe("user");
      expect(finishes[2]?.outcome).toBe("ok");
      expect(finishes[2]?.data?.failure).toBeUndefined();

      const okReport = reports.find((r) => String(r.output ?? "").includes("B9DS_USER_OK_2_REPLY"));
      expect(okReport).toBeDefined();
      expect(okReport!.outcome).toBe("completed");
      expect(String(okReport!.output ?? "")).not.toContain("401");
      expect(statusText).toContain("last work completed");
      expect(statusText).not.toContain("401");
    },
    TIMEOUT * 3,
  );

  test(
    "B11d: TUI user-started helper turn fails with Tool state needs review on malformed reconciliation",
    async () => {
      let reconTries = 0;
      let mainReportCount = 0;
      let failedReport: SubagentReport | null = null;

      const h = await createTuiHarness("b11d-tui-user-reconciliation", (req) => {
        if (isSubagent(req, "worker")) {
          if (userTexts(req).some((t) => t.includes("B11D_USER_RECON"))) {
            reconTries += 1;
            return reconTries === 1 ? providerExecutedToolError() : malformedReconciliationFinish();
          }
          return fakeGatewayFinalText("B11D_INIT_OK");
        }
        const rep = latestReport(req);
        if (rep?.agent === "worker") {
          mainReportCount += 1;
          if (rep.outcome === "failed") {
            failedReport = rep;
            return fakeGatewayFinalText("B11D_MAIN_SAW_FAIL");
          }
          return fakeGatewayFinalText("B11D_MAIN_READY");
        }
        if (hasToolResult(req, "start_worker")) return fakeGatewayFinalText("B11D_MAIN_SENT");
        return subagentCall("start_worker", {
          action: "message",
          agent: "worker",
          message: "B11D_INIT_TASK",
        });
      });

      await h.session.sendText("B11D_MAIN_START");
      await h.session.waitForPane(
        (pane) => pane.includes("B11D_MAIN_READY") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );

      await showAgent(h.session, "worker", "B11D_INIT_OK");
      await h.session.waitForComposer(TIMEOUT);
      await h.session.sendText("B11D_USER_RECON");

      const finishedRecorded = await waitForCondition(
        () => finishesForAgent(h.home, "worker").some((f) => f.work_id?.startsWith("fxuser:")),
        TIMEOUT,
      );
      await waitForCondition(() => mainReportCount >= 2, TIMEOUT);

      await showAgent(h.session, "main", "B11D_MAIN_READY");
      await h.session.waitForPane(
        (pane) => pane.includes("B11D_MAIN_SAW_FAIL") && hasEmptyComposer(pane) && turnSettled(pane),
        TIMEOUT,
      );
      const stderr = readFileSync(h.stderrPath, "utf8");
      await quitCleanly(h.session);

      assertNoLeaksOrCallbackErrors(h);
      expect(stderr).toBe("");
      expect(finishedRecorded).toBe(true);
      expect(reconTries).toBe(2);

      const expected = "Tool state needs review: MalformedToolCallDuringReconciliation";
      const finishes = finishesForAgent(h.home, "worker");
      expect(finishes).toHaveLength(2);
      const userFinish = finishes[1];
      expect(userFinish?.work_id?.startsWith("fxuser:")).toBe(true);
      expect(userFinish?.data?.by).toBe("user");
      expect(userFinish?.outcome).toBe("failed");
      expect(String(userFinish?.data?.failure ?? "")).toContain(expected);
      expect(failedReport).not.toBeNull();
      expect(failedReport!.outcome).toBe("failed");
      expect(String(failedReport!.output ?? "")).toContain(expected);
    },
    TIMEOUT * 3,
  );
});
