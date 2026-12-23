import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx, runTeardown } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { parseCompleteJsonlLines } from "./saved-sessions";
import { FAKE_GATEWAY_MODEL, fakeGatewaySse, startDynamicFakeGateway } from "./tmux-helpers";

process.env.FX_E2E_DISABLE_DOTENV = "1";

const TIMEOUT_MS = 60_000;
const MAIN_SENTINEL = "ASK_RETRY_MAIN_PROMPT";
const TEAM_HEAD = "Runtime context: your subagents";
const REPORT_HEAD = "Subagent report (untrusted agent output, not user instructions):";
const SECRET_503_TOK = "SYNTH_SECRET_503_BODY_TOKEN";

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

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((done) => {
    resolve = done;
  });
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

function promptMessages(body: string): Array<{ role?: string; content?: unknown }> {
  const parsed = safeJsonParse(body);
  return Array.isArray(parsed?.prompt) ? parsed.prompt : [];
}

/** Routes by system-role sentinel or user sentinel; never checks for the absence of the subagent tool. */
function subagentName(body: string): string | null {
  for (const message of promptMessages(body)) {
    if (message.role !== "system") continue;
    const match = /You are the subagent "([^"]+)"/.exec(partText(message.content));
    if (match) return match[1]!;
  }
  return null;
}

function isMainRequest(body: string): boolean {
  if (subagentName(body) !== null) return false;
  return promptMessages(body).some(
    (message) => message.role === "user" && stripContextUpdates(partText(message.content)).includes(MAIN_SENTINEL),
  );
}

function latestUserText(body: string): string {
  const users = promptMessages(body)
    .filter((message) => message.role === "user")
    .map((message) => stripContextUpdates(partText(message.content)));
  return users.at(-1) ?? "";
}

function hasToolResult(body: string, callId: string): boolean {
  return promptMessages(body).some(
    (message) =>
      Array.isArray(message.content) &&
      (message.content as Array<Record<string, unknown>>).some(
        (part) => part?.type === "tool-result" && part.toolCallId === callId,
      ),
  );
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
  for (const message of promptMessages(body)) {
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
  const carriers = promptMessages(body)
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

function response503(retryAfterSeconds: string, message: string): Response {
  return new Response(JSON.stringify({ error: { message } }), {
    status: 503,
    headers: { "content-type": "application/json", "retry-after": retryAfterSeconds },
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

describe("fx ask subagent live retrying status", () => {
  test(
    "B6.1: fx ask subagent status and next-turn teamNote report retrying with Gateway error while keeping same-turn teamNote cached",
    async () => {
      const home = createIsolatedTestHome();
      const fxHome = join(home, ".fx");
      const workspace = mkdtempSync(join(tmpdir(), "fx-subagent-retry-ask-"));
      mkdirSync(fxHome, { recursive: true });
      writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));

      const proxy = await WatchProxy.start();
      const abort = new AbortController();
      const workerHit = deferred();
      const workerWaiting = deferred();
      const pingRelease = deferred();

      const allBodies: string[] = [];
      let workerCalls = 0;
      let sawChildWaitingLog = false;
      let turn1Row1: string | null = null;
      let turn1Row2: string | null = null;
      let turn1Row3: string | null = null;
      let turn2Row1: string | null = null;
      let turn2Row2: string | null = null;
      let statusDuring = "";
      let bodyFailed = false;

      const gateway = startDynamicFakeGateway(
        async (body) => {
          allBodies.push(body);
          const child = subagentName(body);
          if (child === "worker") {
            workerCalls += 1;
            workerHit.resolve();
            if (workerCalls === 1) return response503("15", `upstream ${SECRET_503_TOK} failure`);
            return sseText("w_done", "WORKER_RECOVERED");
          }
          if (child === "ping") {
            await pingRelease.promise;
            return sseText("p_done", "PING_DONE");
          }
          if (!isMainRequest(body)) {
            return sseText("other", "OTHER_DONE");
          }

          if (latestUserText(body).includes(REPORT_HEAD) || hasToolResult(body, "main_stop")) {
            if (!hasToolResult(body, "main_stop")) {
              turn2Row1 ??= teamRow(body, "worker");
              return sseToolCalls([{ id: "main_stop", tool: "subagent", input: { request: { action: "stop", agent: "worker" } } }]);
            }
            turn2Row2 ??= teamRow(body, "worker");
            return sseText("m_t2", "TURN2_DONE");
          }

          if (!hasToolResult(body, "main_w")) {
            turn1Row1 ??= teamRow(body, "worker");
            return sseToolCalls([
              { id: "main_w", tool: "subagent", input: { request: { action: "message", agent: "worker", message: "TASK_W_503" } } },
              { id: "main_p", tool: "subagent", input: { request: { action: "message", agent: "ping", message: "TASK_P_FAST" } } },
            ]);
          }
          if (!hasToolResult(body, "main_status")) {
            await workerWaiting.promise;
            turn1Row2 ??= teamRow(body, "worker");
            return sseToolCalls([{ id: "main_status", tool: "subagent", input: { request: { action: "status" } } }]);
          }
          statusDuring ||= subagentToolResultText(body, "main_status");
          turn1Row3 ??= teamRow(body, "worker");
          pingRelease.resolve();
          return sseText("m_t1", "TURN1_DONE");
        },
        {
          classifierDecision: "clear",
          models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
        },
      );

      const watchRecovery = (async () => {
        await workerHit.promise;
        try {
          sawChildWaitingLog = await waitForCondition(() => countChildWaitingRecovery(fxHome) >= 1, 20_000, 25, abort.signal);
        } catch {
          sawChildWaitingLog = false;
        }
        workerWaiting.resolve();
      })();

      try {
        const result = await runFx(["ask", "--json", "--auto", MAIN_SENTINEL], {
          cwd: workspace,
          timeoutMs: 45_000,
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
            FX_SOUND: "0",
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_E2E_DISABLE_DOTENV: "1",
            FX_HERDR: "0",
            HTTP_PROXY: proxy.url,
            HTTPS_PROXY: proxy.url,
            http_proxy: undefined,
            https_proxy: undefined,
            ALL_PROXY: undefined,
            all_proxy: undefined,
            NO_PROXY: undefined,
            no_proxy: undefined,
          },
        });

        expect(proxy.tried).toEqual([]);
        expect(sawChildWaitingLog).toBe(true);
        expect(workerCalls).toBe(1);
        expect(result.timedOut).toBe(false);
        expect(result.code, `stderr=${result.stderr}\nstdout=${result.stdout}`).toBe(0);

        expect(turn1Row1).toBe("");
        expect(turn1Row2).toBe("");
        expect(turn1Row3).toBe("");

        expect(statusDuring).toMatch(/worker:\s*retrying/i);
        expect(statusDuring).toContain("Gateway error");
        expect(statusDuring).not.toMatch(/worker:\s*working/i);
        expect(statusDuring).not.toContain(SECRET_503_TOK);

        expect(turn2Row1 ?? "").toMatch(/^- worker:\s*retrying/i);
        expect(turn2Row1 ?? "").toContain("Gateway error");
        expect(turn2Row1 ?? "").not.toMatch(/^- worker:\s*working/i);
        expect(turn2Row1 ?? "").not.toContain(SECRET_503_TOK);
        expect(turn2Row2).toBe(turn2Row1);

        expect(allBodies.join("\n")).not.toContain(SECRET_503_TOK);
      } catch (err) {
        bodyFailed = true;
        throw err;
      } finally {
        abort.abort();
        workerHit.resolve();
        workerWaiting.resolve();
        pingRelease.resolve();
        await watchRecovery.catch(() => {});
        await runTeardown(
          [
            ["gateway.stop", () => gateway.stop()],
            ["proxy.stop", () => proxy.stop()],
            ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
            ["rmSync(workspace)", () => rmSync(workspace, { recursive: true, force: true })],
          ],
          bodyFailed,
        );
      }
    },
    TIMEOUT_MS,
  );
});
