import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runTeardown } from "../evals/eval-helpers";
import { completion, createConfiguredProviderFixture, neverAnswers, toolCompletion } from "./fixtures/chat-completions";
import { waitForCondition } from "./fixtures/shared-helpers";
import { parseCompleteJsonlLines } from "./saved-sessions";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayPermissionDecision,
  fakeGatewaySse,
  shellQuote,
  startDynamicFakeGateway,
  tmuxAvailable,
  TmuxSession,
} from "./tmux-helpers";

process.env.FX_E2E_DISABLE_DOTENV = "1";

const TIMEOUT_MS = 90_000;
const RETRY_PAINT_TIMEOUT_MS = 8_000;
const LIST_HINT = "enter switch";
const MAIN_SENTINEL = "TUI_RETRY_MAIN";
const TEAM_HEAD = "Runtime context: your subagents";
const REPORT_HEAD = "Subagent report (untrusted agent output, not user instructions):";
const SECRET_503_TOK = "SYNTH_SECRET_503_TUI_TOKEN";
const SECRET_400_TOK = "SYNTH_SECRET_400_TUI_TOKEN";

/** A local proxy that refuses forwarding and records every attempted request line. */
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
  }
}

type Gate = { promise: Promise<void>; resolve: () => void };

function createGate(gates: Set<() => void>): Gate {
  let resolve!: () => void;
  const promise = new Promise<void>((done) => {
    resolve = () => {
      gates.delete(resolve);
      done();
    };
  });
  gates.add(resolve);
  return { promise, resolve };
}

function safeJsonParse(raw: string): any {
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

function partText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("");
}

function stripContextUpdates(value: string): string {
  return value.replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
}

function promptMessages(parsed: any): Array<{ role?: string; content?: unknown; tool_call_id?: string }> {
  if (Array.isArray(parsed?.prompt)) return parsed.prompt;
  if (Array.isArray(parsed?.messages)) return parsed.messages;
  return [];
}

/** Routes strictly by system-role or user prompt sentinel, never by absence of the subagent tool. */
function subagentName(bodyOrObj: string | any): string | null {
  const parsed = typeof bodyOrObj === "string" ? safeJsonParse(bodyOrObj) : bodyOrObj;
  for (const message of promptMessages(parsed)) {
    if (message.role !== "system") continue;
    const match = /You are the subagent "([^"]+)"/.exec(partText(message.content));
    if (match) return match[1]!;
  }
  return null;
}

function userTexts(bodyOrObj: string | any): string[] {
  const parsed = typeof bodyOrObj === "string" ? safeJsonParse(bodyOrObj) : bodyOrObj;
  return promptMessages(parsed)
    .filter((message) => message.role === "user")
    .map((message) => stripContextUpdates(partText(message.content)));
}

function isMainRequest(bodyOrObj: string | any): boolean {
  if (subagentName(bodyOrObj) !== null) return false;
  return userTexts(bodyOrObj).some((text) => text.includes(MAIN_SENTINEL));
}

function latestUserText(body: string): string {
  return userTexts(body).at(-1) ?? "";
}

function hasToolResult(body: string, callId: string): boolean {
  for (const message of promptMessages(safeJsonParse(body))) {
    if (message.role === "tool" && message.tool_call_id === callId) return true;
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part?.type === "tool-result" && part.toolCallId === callId) return true;
    }
  }
  return false;
}

function extractStrings(value: unknown): string {
  if (typeof value === "string") return value;
  if (Array.isArray(value)) return value.map(extractStrings).join("");
  if (value && typeof value === "object") {
    const rec = value as Record<string, unknown>;
    if ("value" in rec) return extractStrings(rec.value);
    if ("result" in rec) return extractStrings(rec.result);
    return Object.values(rec).map(extractStrings).join("");
  }
  return "";
}

function subagentToolResultText(body: string, callId: string): string {
  for (const message of promptMessages(safeJsonParse(body))) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part?.type !== "tool-result" || part.toolCallId !== callId) continue;
      const raw = extractStrings(part.output);
      const parsed = safeJsonParse(raw);
      if (parsed && typeof parsed === "object" && typeof parsed.result === "string") return parsed.result;
      return raw;
    }
  }
  return "";
}

function teamRow(body: string, agent: string): string {
  const carriers = promptMessages(safeJsonParse(body))
    .filter((message) => message.role === "user")
    .map((message) => partText(message.content))
    .filter((text) => text.includes(TEAM_HEAD));
  const latest = carriers.at(-1) ?? "";
  return latest.split("\n").find((line) => line.startsWith(`- ${agent}:`)) ?? "";
}

function sseText(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function sseToolCalls(calls: Array<{ id: string; tool: string; input: object }>): Response {
  return fakeGatewaySse([
    ...calls.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: call.tool, input: call.input })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function sseHeldStream(id: string, delta: string, finishGate: Gate): Response {
  const encoder = new TextEncoder();
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        const send = (event: object) => {
          if (closed) return;
          controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
        };
        send({ type: "text-delta", id, delta });
        finishGate.promise.then(() => {
          if (closed) return;
          closed = true;
          controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\n`));
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        });
      },
      cancel() {
        closed = true;
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function response503(retryAfter: string, message = "provider temporarily unavailable"): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 503,
    headers: { "content-type": "application/json", "retry-after": retryAfter },
  });
}

function response429(retryAfter: string, message = "rate limit exceeded"): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 429,
    headers: { "content-type": "application/json", "retry-after": retryAfter },
  });
}

function response401(message = "unauthorized"): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 401,
    headers: { "content-type": "application/json" },
  });
}

function response400Refused(detail = "Gateway-executed tool(s) are not available for this team."): Response {
  return new Response(JSON.stringify({ error: { type: "invalid_request_error", message: detail } }), {
    status: 400,
    headers: { "content-type": "application/json" },
  });
}

function countChildWaitingRecovery(fxHome: string): number {
  const sessionsDir = join(fxHome, "sessions", "v2");
  if (!existsSync(sessionsDir)) return 0;
  let count = 0;
  try {
    for (const id of readdirSync(sessionsDir)) {
      const logPath = join(sessionsDir, id, "log.jsonl");
      if (!existsSync(logPath)) continue;
      const lines = parseCompleteJsonlLines<Record<string, any>>(readFileSync(logPath, "utf8"));
      if (lines.length === 0 || lines[0]?.role === "root") continue;
      const latest = lines.filter((line) => line.kind === "item" && line.type === "model_recovery").at(-1);
      if (!latest) continue;
      const data = typeof latest.data === "string" ? safeJsonParse(latest.data) : latest.data;
      if (data?.state === "waiting") count += 1;
    }
  } catch {
    return 0;
  }
  return count;
}

function footerRow(pane: string): string {
  return pane.trimEnd().split("\n").at(-1) ?? "";
}

function waitLineOf(pane: string): string {
  return pane.split("\n").map((line) => line.trim()).find((line) => line.includes("waiting on ")) ?? "";
}

function agentRowPattern(name: string, statePattern = ""): RegExp {
  const head = name === "main" ? "^ {2}main {2,}" : `^ {2}(?:[\u2502 ] )?[\u251c\u2514] ${name} {2,}`;
  return new RegExp(statePattern ? `${head}.* {2,}${statePattern}(?: {2,}|$)` : head, "m");
}

function agentRowLine(pane: string, name: string): string {
  const pat = agentRowPattern(name);
  return pane.split("\n").find((line) => pat.test(line)) ?? "";
}

async function openAgentList(session: TmuxSession): Promise<string> {
  await session.sendKeys("C-x");
  return session.waitForPane((pane) => pane.includes(LIST_HINT), 15_000);
}

async function showAgentByFilter(session: TmuxSession, name: string): Promise<void> {
  await openAgentList(session);
  await session.sendLiteral(name);
  await session.waitForPane((pane) => pane.includes("Agents 1") && composerContains(pane, name), 15_000);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => !pane.includes(LIST_HINT), 15_000);
}

function sentRow(name: string): RegExp {
  return new RegExp(`^\\s*\\S+ (?:Started|Messaged) ${name}\\s*$`, "m");
}

function proxyEnv(proxy: WatchProxy): Record<string, string | undefined> {
  return {
    HTTP_PROXY: proxy.url,
    HTTPS_PROXY: proxy.url,
    http_proxy: undefined,
    https_proxy: undefined,
    ALL_PROXY: undefined,
    all_proxy: undefined,
    NO_PROXY: undefined,
    no_proxy: undefined,
  };
}

interface TuiContext {
  session: TmuxSession;
  home: string;
  fxHome: string;
  workspace: string;
  proxy: WatchProxy;
  gate: () => Gate;
  waitChildWaiting: (count: number, timeoutMs?: number) => Promise<boolean>;
  allBodies: string[];
  stderrPath: string;
}

async function withTui(
  respond: (body: string, gate: () => Gate) => Response | Promise<Response>,
  run: (ctx: TuiContext) => Promise<void>,
  options: {
    setupHome?: (fxHome: string, workspace: string) => void;
    gatewayOptions?: Parameters<typeof startDynamicFakeGateway>[1];
    extraEnv?: Record<string, string | undefined>;
    width?: number;
    height?: number;
  } = {},
) {
  const home = createIsolatedTestHome();
  const fxHome = join(home, ".fx");
  const workspace = mkdtempSync(join(tmpdir(), "fx-tui-subagent-retry-"));
  const stderrPath = join(home, "stderr.log");
  mkdirSync(fxHome, { recursive: true });
  writeFileSync(stderrPath, "");
  writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));
  options.setupHome?.(fxHome, workspace);

  const proxy = await WatchProxy.start();
  const gates = new Set<() => void>();
  const gate = () => createGate(gates);
  const allBodies: string[] = [];
  const abort = new AbortController();
  const gateway = startDynamicFakeGateway(
    (body) => {
      allBodies.push(body);
      return respond(body, gate);
    },
    {
      classifierDecision: "clear",
      models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
      ...options.gatewayOptions,
    },
  );

  let session: TmuxSession | null = null;
  let bodyFailed = false;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: workspace,
      stderrPath,
      width: options.width ?? 120,
      height: options.height ?? 40,
      env: {
        HOME: home,
        FX_HOME: fxHome,
        AI_GATEWAY_API_KEY: "synthetic-key",
        VERCEL_OIDC_TOKEN: undefined,
        VERCEL_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "auto",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_E2E_DISABLE_DOTENV: "1",
        FX_HERDR: "0",
        ...proxyEnv(proxy),
        ...options.extraEnv,
      },
    });
    await session.waitForComposer(30_000);
    await run({
      session,
      home,
      fxHome,
      workspace,
      proxy,
      gate,
      allBodies,
      stderrPath,
      waitChildWaiting: (count, timeoutMs = 20_000) =>
        waitForCondition(() => countChildWaitingRecovery(fxHome) >= count, timeoutMs, 25, abort.signal),
    });
  } catch (err) {
    bodyFailed = true;
    throw err;
  } finally {
    abort.abort();
    for (const release of [...gates]) release();
    const leaked = [...proxy.tried];
    await runTeardown(
      [
        ["session.kill", async () => { if (session) await session.kill(); }],
        ["gateway.stop", () => gateway.stop()],
        ["proxy.stop", () => proxy.stop()],
        ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
        ["rmSync(workspace)", () => rmSync(workspace, { recursive: true, force: true })],
      ],
      bodyFailed || leaked.length > 0,
    );
    if (leaked.length > 0) {
      if (bodyFailed) {
        console.error(`WatchProxy recorded unexpected requests during failed test: ${JSON.stringify(leaked)}`);
      } else {
        throw new Error(`WatchProxy recorded unexpected requests: ${JSON.stringify(leaked)}`);
      }
    }
  }
}

describe.skipIf(!tmuxAvailable())("TUI subagent live retrying status and need_user (B6-B7)", () => {
  test(
    "B6.2: idle main waiting line shows retrying and Gateway error without opening /agents and hides raw error body/ANSI",
    async () => {
      let workerCalls = 0;
      await withTui(
        (body) => {
          if (subagentName(body) === "worker") {
            workerCalls += 1;
            return response503("25", `upstream \u001b[31m${SECRET_503_TOK}\u001b[0m`);
          }
          if (!isMainRequest(body)) return sseText("other", "OTHER");
          if (!hasToolResult(body, "m_w")) {
            return sseToolCalls([{ id: "m_w", tool: "subagent", input: { request: { action: "message", agent: "worker", message: "TASK_B62" } } }]);
          }
          return sseText("m_idle", "MAIN_IDLE_B62");
        },
        async ({ session, proxy, waitChildWaiting }) => {
          await session.sendText(`${MAIN_SENTINEL} b62`);
          await session.waitForReplyAndTurnEnd("MAIN_IDLE_B62", 30_000);
          const sawWaiting = await waitChildWaiting(1);
          expect(proxy.tried).toEqual([]);
          expect(sawWaiting).toBe(true);
          const mainPane = await session
            .waitForPane((pane) => pane.includes("waiting on 1 subagent") && /retrying/i.test(waitLineOf(pane)), RETRY_PAINT_TIMEOUT_MS)
            .catch(() => session.capturePane());
          const mainEscapes = await session.capturePaneEscapes();
          const line = waitLineOf(mainPane);

          await showAgentByFilter(session, "worker");
          const workerPane = await session.waitForPane((pane) => /Gateway error · retrying in \d+s/.test(pane), 15_000);

          expect(proxy.tried).toEqual([]);
          expect(workerCalls).toBe(1);
          expect(workerPane).toMatch(/Gateway error · retrying in \d+s/);
          expect(mainPane).not.toContain(SECRET_503_TOK);
          expect(mainEscapes).not.toContain(SECRET_503_TOK);
          expect(mainEscapes).not.toContain("\u001b[31m");
          expect(line).toContain("waiting on 1 subagent");
          expect(line).toMatch(/retrying/i);
          expect(line).toContain("Gateway error");
        },
      );
    },
    TIMEOUT_MS,
  );

  test(
    "B6.2b: TUI subagent status and next-turn teamNote report live retrying state and Gateway error without leaking raw body",
    async () => {
      let resolveWorkerWaiting!: () => void;
      let releasePing!: () => void;
      const workerWaiting = new Promise<void>((r) => { resolveWorkerWaiting = r; });
      const pingGate = new Promise<void>((r) => { releasePing = r; });

      let workerCalls = 0;
      let statusText = "";
      let turn1Row1: string | null = null;
      let turn1Row2: string | null = null;
      let turn1Row3: string | null = null;
      let turn2Row1: string | null = null;
      let turn2Row2: string | null = null;
      let turn1Done = false;

      try {
        await withTui(
          async (body) => {
            const child = subagentName(body);
            if (child === "worker") {
              workerCalls += 1;
              if (workerCalls === 1) return response503("25", `upstream ${SECRET_503_TOK} failure`);
              return sseText("w_done", "WORKER_B62B_DONE");
            }
            if (child === "ping") {
              await pingGate;
              return sseText("p_done", "PING_B62B_DONE");
            }
            if (!isMainRequest(body)) return sseText("other", "OTHER");

            if (turn1Done) {
              if (!hasToolResult(body, "m_stop")) {
                turn2Row1 ??= teamRow(body, "worker");
                return sseToolCalls([{ id: "m_stop", tool: "subagent", input: { request: { action: "stop", agent: "worker" } } }]);
              }
              turn2Row2 ??= teamRow(body, "worker");
              return sseText("m_t2", "TURN2_DONE_B62B");
            }

            if (!hasToolResult(body, "m_w")) {
              turn1Row1 ??= teamRow(body, "worker");
              return sseToolCalls([
                { id: "m_w", tool: "subagent", input: { request: { action: "message", agent: "worker", message: "TASK_B62B_W" } } },
                { id: "m_p", tool: "subagent", input: { request: { action: "message", agent: "ping", message: "TASK_B62B_P" } } },
              ]);
            }
            if (!hasToolResult(body, "m_status")) {
              await workerWaiting;
              turn1Row2 ??= teamRow(body, "worker");
              return sseToolCalls([{ id: "m_status", tool: "subagent", input: { request: { action: "status" } } }]);
            }
            statusText ||= subagentToolResultText(body, "m_status");
            turn1Row3 ??= teamRow(body, "worker");
            turn1Done = true;
            releasePing();
            return sseText("m_t1", "TURN1_DONE_B62B");
          },
          async ({ session, proxy, allBodies }) => {
            await session.sendText(`${MAIN_SENTINEL} b62b`);
            await session.waitForPane((p) => sentRow("worker").test(p), 30_000);
            // Wait for worker's own screen countdown so the TUI runtime has processed the waiting recovery event.
            await showAgentByFilter(session, "worker");
            await session.waitForPane((p) => /Gateway error · retrying in \d+s/.test(p), 15_000);
            resolveWorkerWaiting();

            await showAgentByFilter(session, "main");
            await session.waitForText("TURN2_DONE_B62B", 30_000);

            expect(proxy.tried).toEqual([]);
            expect(workerCalls).toBe(1);
            expect(allBodies.join("\n")).not.toContain(SECRET_503_TOK);
            expect(statusText).not.toContain(SECRET_503_TOK);
            expect(turn1Row1).toBe("");
            expect(turn1Row2).toBe("");
            expect(turn1Row3).toBe("");

            expect(statusText).toMatch(/worker:\s*retrying/i);
            expect(statusText).toContain("Gateway error");
            expect(statusText).not.toMatch(/worker:\s*working/i);

            expect(turn2Row1 ?? "").toMatch(/^- worker:\s*retrying/i);
            expect(turn2Row1 ?? "").toContain("Gateway error");
            expect(turn2Row1 ?? "").not.toMatch(/^- worker:\s*working/i);
            expect(turn2Row1 ?? "").not.toContain(SECRET_503_TOK);
            expect(turn2Row2).toBe(turn2Row1);
          },
        );
      } finally {
        resolveWorkerWaiting();
        releasePing();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "B6.3a: idle main waiting line stays rendered with retrying for multiple subagents retrying with distinct causes",
    async () => {
      await withTui(
        (body) => {
          const child = subagentName(body);
          if (child === "alpha") return response503("25", "server down");
          if (child === "beta") return response429("25", "too many requests");
          if (!isMainRequest(body)) return sseText("other", "OTHER");
          if (!hasToolResult(body, "m_a")) {
            return sseToolCalls([
              { id: "m_a", tool: "subagent", input: { request: { action: "message", agent: "alpha", message: "TASK_ALPHA" } } },
              { id: "m_b", tool: "subagent", input: { request: { action: "message", agent: "beta", message: "TASK_BETA" } } },
            ]);
          }
          return sseText("m_idle", "MAIN_IDLE_B63A");
        },
        async ({ session, proxy, waitChildWaiting }) => {
          await session.sendText(`${MAIN_SENTINEL} b63a`);
          await session.waitForReplyAndTurnEnd("MAIN_IDLE_B63A", 30_000);
          const sawWaiting = await waitChildWaiting(2);
          expect(proxy.tried).toEqual([]);
          expect(sawWaiting).toBe(true);
          const pane = await session
            .waitForPane((p) => p.includes("waiting on 2 subagents") && /\b2 retrying\b/i.test(waitLineOf(p)), RETRY_PAINT_TIMEOUT_MS)
            .catch(() => session.capturePane());
          const line = waitLineOf(pane);
          const hasGateway = line.includes("Gateway error");
          const hasRateLimit = line.includes("Rate limited");

          expect(proxy.tried).toEqual([]);
          expect(line).toContain("waiting on 2 subagents");
          expect(line).toMatch(/\b2 retrying\b/i);
          expect((hasGateway && hasRateLimit) || ((hasGateway || hasRateLimit) && /\+\s*1(?:\s+more)?\b/i.test(line))).toBe(true);
        },
      );
    },
    TIMEOUT_MS,
  );

  test(
    "B6.3b: idle main waiting line is not dropped when a retrying subagent has a long custom-provider timeout cause",
    async () => {
      // Connection names are capped at 64 bytes; 64 + 79 = 143 bytes of cause_text (> 160-byte wait line budget with wrapper).
      const longProvider = ("local-long-retry-provider-" + "abcdefghij".repeat(5)).slice(0, 64);
      const proxy = await WatchProxy.start();
      const abort = new AbortController();
      let slowpCalls = 0;

      const fixture = createConfiguredProviderFixture((body) => {
        if (subagentName(body) === "slowp") {
          slowpCalls += 1;
          return neverAnswers();
        }
        if (!isMainRequest(body)) return completion("local-model", "OTHER");
        const msgs = promptMessages(body);
        const called = msgs.some((m) => m.role === "tool" && m.tool_call_id === "c_slowp");
        if (!called) {
          return toolCompletion(
            "local-model",
            "subagent",
            { request: { action: "message", agent: "slowp", message: "TASK_SLOWP" } },
            "c_slowp",
          );
        }
        return completion("local-model", "MAIN_IDLE_B63B");
      });

      const fxHome = join(fixture.home, ".fx");
      const stderrPath = join(fixture.home, "stderr.log");
      writeFileSync(stderrPath, "");
      const providers = fixture.settings.providers as Record<string, unknown>;
      providers[longProvider] = { ...fixture.settings.providers.local, timeouts: { first_response_ms: 1000 } };
      (fixture.settings.models as Record<string, string>)[longProvider] = "local-model";
      fixture.settings.provider = longProvider;
      fixture.settings.permission_mode = "auto";
      (fixture.settings as Record<string, unknown>).sandbox = "none";
      fixture.save();

      let session: TmuxSession | null = null;
      let bodyFailed = false;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: fixture.workspace,
          stderrPath,
          width: 140,
          height: 40,
          env: {
            ...fixture.env,
            FX_HOME: fxHome,
            VERCEL_TOKEN: undefined,
            FX_TEST_GATEWAY_CHAT_URL: fixture.env.FX_GATEWAY_CHAT_URL,
            FX_TEST_GATEWAY_MODELS_URL: fixture.env.FX_GATEWAY_BASE_URL,
            FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
            FX_DISABLE_KEYCHAIN: "1",
            FX_E2E_DISABLE_DOTENV: "1",
            FX_HERDR: "0",
            ...proxyEnv(proxy),
          },
        });
        await session.waitForComposer(30_000);
        await session.sendText(`${MAIN_SENTINEL} b63b`);
        await session.waitForReplyAndTurnEnd("MAIN_IDLE_B63B", 30_000);
        const sawWaiting = await waitForCondition(() => countChildWaitingRecovery(fxHome) >= 1, 20_000, 25, abort.signal);
        expect(proxy.tried).toEqual([]);
        expect(sawWaiting).toBe(true);
        const pane = await session
          .waitForPane((p) => p.includes("waiting on 1 subagent") && /retrying/i.test(waitLineOf(p)), RETRY_PAINT_TIMEOUT_MS)
          .catch(() => session!.capturePane());
        const line = waitLineOf(pane);
        const openParens = (line.match(/\(/g) ?? []).length;
        const closeParens = (line.match(/\)/g) ?? []).length;

        expect(proxy.tried).toEqual([]);
        expect(slowpCalls).toBeGreaterThanOrEqual(1);
        expect(line).toContain("waiting on 1 subagent");
        expect(openParens).toBeGreaterThanOrEqual(1);
        expect(openParens).toBe(closeParens);
        expect(line).toMatch(/retrying/i);
        expect(line).toContain("local-long-retry");
      } catch (err) {
        bodyFailed = true;
        throw err;
      } finally {
        abort.abort();
        const leaked = [...proxy.tried];
        await runTeardown(
          [
            ["session.kill", async () => { if (session) await session.kill(); }],
            ["fixture.close", () => fixture.close()],
            ["proxy.stop", () => proxy.stop()],
          ],
          bodyFailed || leaked.length > 0,
        );
        if (leaked.length > 0) {
          if (bodyFailed) {
            console.error(`WatchProxy recorded unexpected requests during failed B6.3b: ${JSON.stringify(leaked)}`);
          } else {
            throw new Error(`WatchProxy recorded unexpected requests during B6.3b: ${JSON.stringify(leaked)}`);
          }
        }
      }
    },
    TIMEOUT_MS,
  );

  test(
    "B6.4a: active streaming main footer shows retrying and Gateway error",
    async () => {
      let finishStream!: () => void;
      const streamGate: Gate = {
        promise: new Promise<void>((r) => { finishStream = r; }),
        resolve: () => finishStream(),
      };
      try {
        await withTui(
          (body) => {
            if (subagentName(body) === "retryer") return response503("25", "upstream down");
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (!hasToolResult(body, "m_r")) {
              return sseToolCalls([{ id: "m_r", tool: "subagent", input: { request: { action: "message", agent: "retryer", message: "TASK_R" } } }]);
            }
            return sseHeldStream("m_stream", "MAIN_STREAMING_B64A", streamGate);
          },
          async ({ session, proxy, waitChildWaiting }) => {
            await session.sendText(`${MAIN_SENTINEL} b64a`);
            await session.waitForText("MAIN_STREAMING_B64A", 30_000);
            const sawWaiting = await waitChildWaiting(1);
            expect(proxy.tried).toEqual([]);
            expect(sawWaiting).toBe(true);
            const pane = await session
              .waitForPane((p) => p.includes("MAIN_STREAMING_B64A") && /retrying/i.test(footerRow(p)), RETRY_PAINT_TIMEOUT_MS)
              .catch(() => session.capturePane());
            const footer = footerRow(pane);

            expect(proxy.tried).toEqual([]);
            expect(footer).toMatch(/retrying/i);
            expect(footer).toContain("Gateway error");
            expect(footer).not.toContain("1 subagent working");
          },
        );
      } finally {
        streamGate.resolve();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "B6.4b: footer keeps retrying indicator visible beside a hidden waiting child while keeping the shown card quiet",
    async () => {
      let finishStream!: () => void;
      let releaseStuckb!: () => void;
      const streamGate: Gate = {
        promise: new Promise<void>((r) => { finishStream = r; }),
        resolve: () => finishStream(),
      };
      const stuckbGate = new Promise<void>((r) => { releaseStuckb = r; });
      try {
        await withTui(
          async (body) => {
            const child = subagentName(body);
            if (child === "stucka") return response400Refused("refused a");
            if (child === "stuckb") {
              await stuckbGate;
              return response400Refused("refused b");
            }
            if (child === "retryer") return response503("25", "upstream down");
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (!hasToolResult(body, "m_sa")) {
              return sseToolCalls([
                { id: "m_sa", tool: "subagent", input: { request: { action: "message", agent: "stucka", message: "TASK_SA" } } },
                { id: "m_sb", tool: "subagent", input: { request: { action: "message", agent: "stuckb", message: "TASK_SB" } } },
                { id: "m_r", tool: "subagent", input: { request: { action: "message", agent: "retryer", message: "TASK_R" } } },
              ]);
            }
            return sseHeldStream("m_stream", "MAIN_STREAMING_B64B", streamGate);
          },
          async ({ session, proxy, waitChildWaiting }) => {
            await session.sendText(`${MAIN_SENTINEL} b64b`);
            await session.waitForText("MAIN_STREAMING_B64B", 30_000);
            const sawWaiting = await waitChildWaiting(1);
            expect(proxy.tried).toEqual([]);
            expect(sawWaiting).toBe(true);
            await session.waitForText("stucka: The provider rejected this request", 20_000);
            releaseStuckb();
            await session.waitForPane((p) => footerRow(p).includes("stuckb needs you"), 20_000);
            const pane = await session
              .waitForPane((p) => footerRow(p).includes("stuckb needs you") && /retrying/i.test(footerRow(p)), RETRY_PAINT_TIMEOUT_MS)
              .catch(() => session.capturePane());
            const footer = footerRow(pane);

            expect(proxy.tried).toEqual([]);
            expect(footer).not.toContain("stucka needs you");
            expect(footer).toContain("stuckb needs you");
            expect(footer).toMatch(/retrying/i);
            expect(footer).toContain("Gateway error");
          },
          { width: 160 },
        );
      } finally {
        releaseStuckb();
        streamGate.resolve();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "B6.5a: /agents shows retrying for a retrying subagent and sorts it in the active tier above idle and failed rows",
    async () => {
      let hold1!: () => void;
      let hold3!: () => void;
      const w1Gate = new Promise<void>((r) => { hold1 = r; });
      const w3Gate = new Promise<void>((r) => { hold3 = r; });
      let w1Hit = false;
      let w3Hit = false;
      try {
        await withTui(
          async (body) => {
            const child = subagentName(body);
            if (child === "idler") return sseText("i_done", "IDLER_DONE");
            if (child === "worker1") {
              w1Hit = true;
              await w1Gate;
              return sseText("w1_done", "W1_DONE");
            }
            if (child === "retry2") return response503("25", "upstream down");
            if (child === "worker3") {
              w3Hit = true;
              await w3Gate;
              return sseText("w3_done", "W3_DONE");
            }
            if (child === "fail4") return response401("denied");
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (latestUserText(body).includes(REPORT_HEAD)) return sseText("m_rep", "MAIN_SAW_FAIL4");
            if (!hasToolResult(body, "m_i")) {
              return sseToolCalls([
                { id: "m_i", tool: "subagent", input: { request: { action: "message", agent: "idler", message: "TASK_I", report: "never" } } },
                { id: "m_1", tool: "subagent", input: { request: { action: "message", agent: "worker1", message: "TASK_1", report: "never" } } },
                { id: "m_2", tool: "subagent", input: { request: { action: "message", agent: "retry2", message: "TASK_2", report: "never" } } },
                { id: "m_3", tool: "subagent", input: { request: { action: "message", agent: "worker3", message: "TASK_3", report: "never" } } },
                { id: "m_4", tool: "subagent", input: { request: { action: "message", agent: "fail4", message: "TASK_4" } } },
              ]);
            }
            return sseText("m_idle", "MAIN_IDLE_B65A");
          },
          async ({ session, proxy, waitChildWaiting }) => {
            await session.sendText(`${MAIN_SENTINEL} b65a`);
            await session.waitForReplyAndTurnEnd("MAIN_SAW_FAIL4", 30_000);
            const sawWorkers = await waitForCondition(() => w1Hit && w3Hit, 15_000);
            const sawWaiting = await waitChildWaiting(1);
            expect(proxy.tried).toEqual([]);
            expect(sawWorkers).toBe(true);
            expect(sawWaiting).toBe(true);

            await openAgentList(session);
            await session.waitForPane(
              (p) =>
                agentRowPattern("idler", "idle").test(p) &&
                agentRowPattern("fail4", "failed").test(p) &&
                agentRowPattern("worker1", "working(?: \\S+)?").test(p) &&
                agentRowPattern("worker3", "working(?: \\S+)?").test(p) &&
                agentRowPattern("retry2").test(p),
              15_000,
            );
            const list = await session
              .waitForPane((p) => /\bretrying\b/i.test(agentRowLine(p, "retry2")), RETRY_PAINT_TIMEOUT_MS)
              .catch(() => session.capturePane());

            const r2Line = agentRowLine(list, "retry2");
            const pos = (name: string) => list.search(agentRowPattern(name));

            expect(proxy.tried).toEqual([]);
            expect(r2Line).toMatch(/\bretrying\b/i);
            expect(r2Line).not.toMatch(/\bworking\b/i);
            expect(pos("main")).toBeGreaterThanOrEqual(0);
            expect(pos("main")).toBeLessThan(pos("worker1"));
            expect(pos("worker1")).toBeLessThan(pos("retry2"));
            expect(pos("retry2")).toBeLessThan(pos("worker3"));
            expect(pos("worker3")).toBeLessThan(pos("fail4"));
            expect(pos("worker3")).toBeLessThan(pos("idler"));
          },
        );
      } finally {
        hold1();
        hold3();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "B6.5b: /agents shows retrying for main when main itself is retrying",
    async () => {
      let holdHelper!: () => void;
      const helperGate = new Promise<void>((r) => { holdHelper = r; });
      try {
        await withTui(
          async (body) => {
            if (subagentName(body) === "helper") {
              await helperGate;
              return sseText("h_done", "HELPER_DONE");
            }
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (latestUserText(body).includes("TRIGGER_MAIN_503")) {
              return response503("25", "main upstream down");
            }
            if (!hasToolResult(body, "m_h")) {
              return sseToolCalls([{ id: "m_h", tool: "subagent", input: { request: { action: "message", agent: "helper", message: "TASK_H", report: "never" } } }]);
            }
            return sseText("m_ready", "MAIN_READY_B65B");
          },
          async ({ session, proxy }) => {
            await session.sendText(`${MAIN_SENTINEL} b65b`);
            await session.waitForReplyAndTurnEnd("MAIN_READY_B65B", 30_000);
            await session.waitForComposer(15_000);
            await session.sendText(`${MAIN_SENTINEL} TRIGGER_MAIN_503`);
            await session.waitForPane((p) => /Gateway error · retrying in \d+s/.test(p), 15_000);

            await openAgentList(session);
            const list = await session
              .waitForPane((p) => /\bretrying\b/i.test(agentRowLine(p, "main")), RETRY_PAINT_TIMEOUT_MS)
              .catch(() => session.capturePane());
            const mainLine = agentRowLine(list, "main");

            expect(proxy.tried).toEqual([]);
            expect(mainLine).toMatch(/\bretrying\b/i);
            expect(mainLine).not.toMatch(/\bworking\b/i);
            expect(mainLine).not.toMatch(/\bidle\b/i);
          },
        );
      } finally {
        holdHelper();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "B7.1: TUI HTTP 400 need_user reports waiting for the user in status and next-turn teamNote without leaking error detail",
    async () => {
      let resolveCard!: () => void;
      let releasePing!: () => void;
      const cardShown = new Promise<void>((r) => { resolveCard = r; });
      const pingGate = new Promise<void>((r) => { releasePing = r; });

      let statusText = "";
      let turn1Row1: string | null = null;
      let turn1Row2: string | null = null;
      let turn2Row1: string | null = null;
      let turn2Row2: string | null = null;
      let turn1Done = false;

      try {
        await withTui(
          async (body) => {
            const child = subagentName(body);
            if (child === "refuser") {
              return response400Refused(`provider rejected because ${SECRET_400_TOK}`);
            }
            if (child === "ping") {
              await pingGate;
              return sseText("p_done", "PING_B71_DONE");
            }
            if (!isMainRequest(body)) return sseText("other", "OTHER");

            if (turn1Done) {
              if (!hasToolResult(body, "m_stop")) {
                turn2Row1 ??= teamRow(body, "refuser");
                return sseToolCalls([{ id: "m_stop", tool: "subagent", input: { request: { action: "stop", agent: "refuser" } } }]);
              }
              turn2Row2 ??= teamRow(body, "refuser");
              return sseText("m_t2", "TURN2_DONE_B71");
            }

            if (!hasToolResult(body, "m_ref")) {
              return sseToolCalls([
                { id: "m_ref", tool: "subagent", input: { request: { action: "message", agent: "refuser", message: "TASK_REFUSE" } } },
                { id: "m_ping", tool: "subagent", input: { request: { action: "message", agent: "ping", message: "TASK_PING" } } },
              ]);
            }
            if (!hasToolResult(body, "m_status")) {
              await cardShown;
              turn1Row1 ??= teamRow(body, "refuser");
              return sseToolCalls([{ id: "m_status", tool: "subagent", input: { request: { action: "status" } } }]);
            }
            statusText ||= subagentToolResultText(body, "m_status");
            turn1Row2 ??= teamRow(body, "refuser");
            turn1Done = true;
            releasePing();
            return sseText("m_t1", "TURN1_DONE_B71");
          },
          async ({ session, proxy, allBodies }) => {
            await session.sendText(`${MAIN_SENTINEL} b71`);
            await session.waitForPane(
              (p) => p.includes("refuser: The provider rejected this request") && p.includes("Open refuser's screen"),
              30_000,
            );
            resolveCard();
            await session.waitForText("TURN2_DONE_B71", 30_000);

            expect(proxy.tried).toEqual([]);
            expect(allBodies.join("\n")).not.toContain(SECRET_400_TOK);
            expect(statusText).not.toContain(SECRET_400_TOK);
            expect(turn1Row1).toBe("");
            expect(turn1Row2).toBe("");

            expect(statusText).toMatch(/refuser:\s*waiting for the user/i);
            expect(statusText).not.toMatch(/refuser:\s*working/i);
            expect(turn2Row1 ?? "").toMatch(/^- refuser:\s*waiting for the user/i);
            expect(turn2Row1 ?? "").not.toMatch(/^- refuser:\s*working/i);
            expect(turn2Row1 ?? "").not.toContain(SECRET_400_TOK);
            expect(turn2Row2).toBe(turn2Row1);
          },
        );
      } finally {
        resolveCard();
        releasePing();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "C6.1: single Escape on main or on a retrying subagent screen does not cancel automatic retry and no wait card pops up",
    async () => {
      let workerCalls = 0;
      await withTui(
        (body) => {
          if (subagentName(body) === "worker") {
            workerCalls += 1;
            if (workerCalls === 1) return response503("2", "first 503");
            if (workerCalls === 2) return response503("10", "second 503");
            return sseText("w_ok", "WORKER_C61_DONE");
          }
          if (!isMainRequest(body)) return sseText("other", "OTHER");
          if (latestUserText(body).includes(REPORT_HEAD)) return sseText("m_rep", "MAIN_SAW_C61");
          if (!hasToolResult(body, "m_w")) {
            return sseToolCalls([{ id: "m_w", tool: "subagent", input: { request: { action: "message", agent: "worker", message: "TASK_C61" } } }]);
          }
          return sseText("m_idle", "MAIN_IDLE_C61");
        },
        async ({ session, proxy, waitChildWaiting, allBodies }) => {
          await session.sendText(`${MAIN_SENTINEL} c61`);
          await session.waitForReplyAndTurnEnd("MAIN_IDLE_C61", 30_000);
          const sawWaiting = await waitChildWaiting(1);
          expect(proxy.tried).toEqual([]);
          expect(sawWaiting).toBe(true);

          const mainPane = await session.capturePane();
          expect(mainPane).not.toContain("Open worker's screen");
          expect(mainPane).not.toContain("Stop worker");
          expect(mainPane).not.toContain("The provider rejected this request");

          // Single Esc on main must not cancel worker's automatic retry.
          await session.sendKeys("Escape");
          const sawAttempt2 = await waitForCondition(() => workerCalls >= 2, 15_000);
          expect(proxy.tried).toEqual([]);
          expect(sawAttempt2).toBe(true);

          // Switch to worker's screen during attempt 2's 10s backoff; single Esc only arms interrupt.
          await showAgentByFilter(session, "worker");
          await session.waitForPane((p) => /Gateway error · retrying in \d+s \(try 3\)/.test(p), 10_000);
          await session.sendKeys("Escape");
          await session.waitForText("esc again to interrupt", 10_000);

          // Do not press Esc again: retry 3 fires and succeeds; no need-user wait note is sent to parent.
          await session.waitForText("WORKER_C61_DONE", 25_000);
          const donePane = await session.capturePane();
          const joinedBodies = allBodies.join("\n");
          expect(proxy.tried).toEqual([]);
          expect(workerCalls).toBe(3);
          expect(donePane).not.toContain("\u25aa Cancelled");
          expect(joinedBodies).not.toContain("waits for the user");
          expect(joinedBodies).not.toContain("Only the user can continue it");
          expect(joinedBodies).not.toContain("waits for a follow-up");
        },
      );
    },
    TIMEOUT_MS,
  );

  test(
    "C6.2: safety_review 503 retry does not show the subagent as retrying on main, footer, /agents, or status",
    async () => {
      let resolveReview!: () => void;
      const reviewWaiting = new Promise<void>((r) => { resolveReview = r; });
      let statusText = "";
      try {
        await withTui(
          async (body) => {
            if (subagentName(body) === "runner") {
              if (!hasToolResult(body, "r_sh")) {
                return sseToolCalls([{ id: "r_sh", tool: "shell", input: { action: "run", command: "touch sf-marker.txt" } }]);
              }
              return sseText("r_done", "RUNNER_DONE");
            }
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (!hasToolResult(body, "m_r")) {
              return sseToolCalls([
                { id: "m_r", tool: "subagent", input: { request: { action: "message", agent: "runner", message: "TASK_SF", profile: "runner" } } },
              ]);
            }
            if (!hasToolResult(body, "m_status")) {
              await reviewWaiting;
              return sseToolCalls([{ id: "m_status", tool: "subagent", input: { request: { action: "status" } } }]);
            }
            statusText ||= subagentToolResultText(body, "m_status");
            return sseText("m_idle", "MAIN_IDLE_C62");
          },
          async ({ session, proxy, workspace }) => {
            await session.sendText(`${MAIN_SENTINEL} c62`);
            await session.waitForPane((p) => sentRow("runner").test(p), 30_000);

            await showAgentByFilter(session, "runner");
            const runnerPane = await session.waitForPane((p) => p.includes("Waiting for safety review · retrying in"), 20_000);
            resolveReview();

            await showAgentByFilter(session, "main");
            await session.waitForReplyAndTurnEnd("MAIN_IDLE_C62", 20_000);
            const mainPane = await session.waitForPane((p) => p.includes("waiting on 1 subagent"), 15_000);
            const agentsPane = await openAgentList(session);

            const mainWait = waitLineOf(mainPane);
            const mainFooter = footerRow(mainPane);
            const runnerRow = agentRowLine(agentsPane, "runner");

            expect(proxy.tried).toEqual([]);
            expect(runnerPane).toContain("Waiting for safety review · retrying in");
            expect(mainWait).toContain("waiting on 1 subagent");
            expect(mainWait).not.toMatch(/retrying/i);
            expect(mainFooter).toContain("main \u2193");
            expect(mainFooter).not.toMatch(/retrying/i);
            expect(runnerRow).toMatch(/\bworking\b/i);
            expect(runnerRow).not.toMatch(/\bretrying\b/i);
            expect(statusText).toMatch(/runner:/i);
            expect(statusText).not.toMatch(/runner:\s*retrying/i);
            expect(existsSync(join(workspace, "sf-marker.txt"))).toBe(false);
          },
          {
            setupHome: (fxHome) => {
              const dir = join(fxHome, "agents", "runner");
              mkdirSync(dir, { recursive: true });
              writeFileSync(join(dir, "profile.json"), JSON.stringify({ description: "Runs shell", tools: ["shell"] }));
            },
            gatewayOptions: {
              classifierResponses: [
                () => response503("25", "reviewer busy"),
                () => fakeGatewayPermissionDecision("clear", "c62_clear"),
              ],
            },
          },
        );
      } finally {
        resolveReview();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "C7.1: HTTP 400 need_user keeps footer quiet for the shown card and distinguishes waiting vs needs you in /agents",
    async () => {
      let releaseBeta!: () => void;
      const betaGate = new Promise<void>((r) => { releaseBeta = r; });
      try {
        await withTui(
          async (body) => {
            const child = subagentName(body);
            if (child === "alpha") return response400Refused("refused alpha");
            if (child === "beta") {
              await betaGate;
              return response400Refused("refused beta");
            }
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (!hasToolResult(body, "m_a")) {
              return sseToolCalls([
                { id: "m_a", tool: "subagent", input: { request: { action: "message", agent: "alpha", message: "TASK_A" } } },
                { id: "m_b", tool: "subagent", input: { request: { action: "message", agent: "beta", message: "TASK_B" } } },
              ]);
            }
            return sseText("m_done", "MAIN_DONE_C71");
          },
          async ({ session, proxy }) => {
            await session.sendText(`${MAIN_SENTINEL} c71`);
            await session.waitForText("alpha: The provider rejected this request", 30_000);
            releaseBeta();
            const mainPane = await session.waitForPane((p) => footerRow(p).includes("beta needs you"), 20_000);
            const footer = footerRow(mainPane);

            await openAgentList(session);
            const list = await session.waitForPane(
              (p) => agentRowPattern("alpha", "waiting").test(p) && agentRowPattern("beta", "needs you").test(p),
              15_000,
            );

            expect(proxy.tried).toEqual([]);
            expect(footer).not.toContain("alpha needs you");
            expect(footer).toContain("beta needs you");
            expect(list).toMatch(agentRowPattern("alpha", "waiting"));
            expect(list).toMatch(agentRowPattern("beta", "needs you"));
          },
        );
      } finally {
        releaseBeta();
      }
    },
    TIMEOUT_MS,
  );

  test(
    "C7.2: plain working subagent keeps unchanged idle waiting line and footer",
    async () => {
      let releaseWorker!: () => void;
      const workerGate = new Promise<void>((r) => { releaseWorker = r; });
      try {
        await withTui(
          async (body) => {
            if (subagentName(body) === "worker") {
              await workerGate;
              return sseText("w_done", "WORKER_DONE");
            }
            if (!isMainRequest(body)) return sseText("other", "OTHER");
            if (!hasToolResult(body, "m_w")) {
              return sseToolCalls([{ id: "m_w", tool: "subagent", input: { request: { action: "message", agent: "worker", message: "TASK_W" } } }]);
            }
            return sseText("m_idle", "MAIN_IDLE_C72");
          },
          async ({ session, proxy }) => {
            await session.sendText(`${MAIN_SENTINEL} c72`);
            await session.waitForReplyAndTurnEnd("MAIN_IDLE_C72", 30_000);
            const pane = await session.waitForPane(
              (p) => /\u2022 waiting on 1 subagent \(\d+s\) \u00b7 \u2193 to view/.test(p) && footerRow(p).includes("1 subagent working \u00b7 main \u2193"),
              20_000,
            );

            expect(proxy.tried).toEqual([]);
            expect(pane).toMatch(/\u2022 waiting on 1 subagent \(\d+s\) \u00b7 \u2193 to view/);
            expect(footerRow(pane)).toContain("1 subagent working \u00b7 main \u2193");
            expect(pane).not.toMatch(/retrying/i);
          },
        );
      } finally {
        releaseWorker();
      }
    },
    TIMEOUT_MS,
  );
});
