import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer, type Server, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";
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

  test(
    "outside fuzz (fixed seed 0x7516f00d): fake gateway sends random split retry/need_user responses with secrets and ANSI without crash, hang, lost text, or secret leak",
    async () => {
      const FUZZ_SEED = 0x7516f00d;
      const SECRET_KEY_BODY = "RetryFuzzSecret9876543210abcdef";
      const SECRET_KEY = `sk-proj-${SECRET_KEY_BODY}`;
      const SECRET_BEARER_BODY = "retry-fuzz-bearer-123456";
      const SECRET_BEARER = `Bearer ${SECRET_BEARER_BODY}`;
      const SECRET_PROBES = [SECRET_KEY, SECRET_KEY_BODY, SECRET_BEARER, SECRET_BEARER_BODY];
      const ESC = "\x1b";

      function mulberry32(seed: number): () => number {
        let state = seed >>> 0;
        return () => {
          state = (state + 0x6d2b79f5) >>> 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
        };
      }

      function pick<T>(rng: () => number, items: readonly T[]): T {
        return items[Math.floor(rng() * items.length)]!;
      }

      function shuffle<T>(rng: () => number, items: T[]): T[] {
        for (let i = items.length - 1; i > 0; i -= 1) {
          const j = Math.floor(rng() * (i + 1));
          const tmp = items[i]!;
          items[i] = items[j]!;
          items[j] = tmp;
        }
        return items;
      }

      function hasBalancedParens(text: string): boolean {
        let depth = 0;
        for (const ch of text) {
          if (ch === "(") depth += 1;
          else if (ch === ")") {
            depth -= 1;
            if (depth < 0) return false;
          }
        }
        return depth === 0;
      }

      function decodeChunked(buf: Buffer): { done: boolean; body: Buffer } {
        const parts: Buffer[] = [];
        let offset = 0;
        while (true) {
          const lineEnd = buf.indexOf("\r\n", offset, "latin1");
          if (lineEnd < 0) return { done: false, body: Buffer.alloc(0) };
          const sizeHex = buf.subarray(offset, lineEnd).toString("latin1").split(";")[0]!.trim();
          const size = Number.parseInt(sizeHex, 16);
          if (!Number.isFinite(size) || size < 0) return { done: true, body: Buffer.concat(parts) };
          offset = lineEnd + 2;
          if (size === 0) {
            if (buf.length < offset + 2) return { done: false, body: Buffer.alloc(0) };
            return { done: true, body: Buffer.concat(parts) };
          }
          if (buf.length < offset + size + 2) return { done: false, body: Buffer.alloc(0) };
          parts.push(buf.subarray(offset, offset + size));
          offset += size + 2;
        }
      }

      function parseHttpRequest(buf: Buffer): { method: string; path: string; body: string } | null {
        const headEnd = buf.indexOf("\r\n\r\n", 0, "latin1");
        if (headEnd < 0) return null;
        const headerLines = buf.subarray(0, headEnd).toString("latin1").split("\r\n");
        const [method = "", target = "/"] = (headerLines[0] ?? "").split(" ");
        const headers: Record<string, string> = {};
        for (const line of headerLines.slice(1)) {
          const colon = line.indexOf(":");
          if (colon < 0) continue;
          headers[line.slice(0, colon).trim().toLowerCase()] = line.slice(colon + 1).trim();
        }
        const rest = buf.subarray(headEnd + 4);
        let rawBody: Buffer;
        if (headers["transfer-encoding"]?.toLowerCase().includes("chunked")) {
          const decoded = decodeChunked(rest);
          if (!decoded.done) return null;
          rawBody = decoded.body;
        } else {
          const contentLength = Number.parseInt(headers["content-length"] ?? "0", 10);
          const need = Number.isFinite(contentLength) && contentLength > 0 ? contentLength : 0;
          if (rest.length < need) return null;
          rawBody = rest.subarray(0, need);
        }
        const bodyBuf = headers["content-encoding"]?.toLowerCase() === "gzip" ? gunzipSync(rawBody) : rawBody;
        const path = target.split("?")[0] ?? "/";
        return { method, path, body: bodyBuf.toString("utf8") };
      }

      function sseBytes(events: object[]): Buffer {
        return Buffer.from(`${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`, "utf8");
      }

      function rawHttp(status: number, reason: string, headers: Record<string, string>, body: Buffer, omitLength = false): Buffer {
        const lines = [`HTTP/1.1 ${status} ${reason}`];
        for (const [key, value] of Object.entries(headers)) lines.push(`${key}: ${value}`);
        if (!omitLength) lines.push(`content-length: ${body.length}`);
        lines.push("connection: close", "", "");
        return Buffer.concat([Buffer.from(lines.join("\r\n"), "latin1"), body]);
      }

      function writeFragmented(
        socket: Socket,
        raw: Buffer,
        chunkSeed: number,
        errors: string[],
        destroyAfterBytes?: number,
        onDone?: () => void,
      ): void {
        const chunkRng = mulberry32(chunkSeed);
        const limit = destroyAfterBytes === undefined ? raw.length : Math.min(raw.length, destroyAfterBytes);
        let offset = 0;
        let finished = false;
        const finish = () => {
          if (finished) return;
          finished = true;
          onDone?.();
        };
        const pump = () => {
          if (socket.destroyed || !socket.writable) {
            finish();
            return;
          }
          try {
            if (offset >= limit) {
              if (destroyAfterBytes !== undefined) {
                socket.destroy();
                finish();
              } else {
                socket.end(() => finish());
              }
              return;
            }
            const step = 1 + Math.floor(chunkRng() * 13);
            const end = Math.min(limit, offset + step);
            socket.write(raw.subarray(offset, end));
            offset = end;
            setImmediate(pump);
          } catch (err) {
            errors.push(`writeFragmented: ${String(err)}`);
            try {
              socket.destroy();
            } catch {}
            finish();
          }
        };
        setImmediate(pump);
      }

      type RawReply = { raw: Buffer; chunkSeed: number; destroyAfterBytes?: number; onDone?: () => void };

      async function startRawSplitGateway(
        onPost: (path: string, body: string) => Promise<RawReply>,
        errors: string[],
      ) {
        const sockets = new Set<Socket>();
        let stopped = false;
        const server = createServer((socket) => {
          if (stopped) {
            socket.destroy();
            return;
          }
          sockets.add(socket);
          socket.setNoDelay(true);
          let buf = Buffer.alloc(0);
          let handled = false;
          socket.on("error", () => {});
          socket.on("close", () => sockets.delete(socket));
          socket.on("data", (chunk) => {
            if (handled || stopped) return;
            try {
              buf = Buffer.concat([buf, chunk]);
              const req = parseHttpRequest(buf);
              if (!req) return;
              handled = true;
              if (req.path === "/coding-agent/v1/models") {
                const body = Buffer.from(JSON.stringify({ data: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] }), "utf8");
                writeFragmented(socket, rawHttp(200, "OK", { "content-type": "application/json" }, body), 0x11, errors);
                return;
              }
              if (req.method !== "POST") {
                writeFragmented(socket, rawHttp(404, "Not Found", { "content-type": "text/plain" }, Buffer.from("not found")), 0x12, errors);
                return;
              }
              onPost(req.path, req.body).then(
                (reply) => {
                  if (stopped || socket.destroyed) {
                    reply.onDone?.();
                    return;
                  }
                  writeFragmented(socket, reply.raw, reply.chunkSeed, errors, reply.destroyAfterBytes, reply.onDone);
                },
                (err) => {
                  errors.push(`onPost: ${String(err)}`);
                  try {
                    socket.destroy();
                  } catch {}
                },
              );
            } catch (err) {
              errors.push(`socket.data: ${String(err)}`);
              try {
                socket.destroy();
              } catch {}
            }
          });
        });
        await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
        const port = (server.address() as AddressInfo).port;
        return {
          baseUrl: `http://127.0.0.1:${port}`,
          chatUrl: `http://127.0.0.1:${port}/v4/ai/language-model`,
          stop() {
            stopped = true;
            for (const socket of sockets) {
              try {
                socket.destroy();
              } catch {}
            }
            sockets.clear();
            server.close();
          },
        };
      }

      function childRecoveryObserved(fxHome: string): boolean {
        const sessionsDir = join(fxHome, "sessions", "v2");
        if (!existsSync(sessionsDir)) return false;
        try {
          for (const id of readdirSync(sessionsDir)) {
            const logPath = join(sessionsDir, id, "log.jsonl");
            if (!existsSync(logPath)) continue;
            const lines = parseCompleteJsonlLines<Record<string, any>>(readFileSync(logPath, "utf8"));
            if (lines.length === 0 || lines[0]?.role === "root") continue;
            for (let i = lines.length - 1; i >= 0; i -= 1) {
              const line = lines[i]!;
              if (line.kind === "item" && line.type === "model_recovery") {
                const data = typeof line.data === "string" ? safeJsonParse(line.data) : line.data;
                if (typeof data?.state === "string") return true;
                break;
              }
            }
            if (lines.some((line) => line.kind === "item" && (line.type === "turn_end" || line.type === "error"))) return true;
          }
        } catch {
          return false;
        }
        return false;
      }

      type FaultSpec =
        | { kind: "http_retry"; status: 503 | 502 | 500 | 429; retryAfter: string | null }
        | { kind: "tcp_drop" }
        | { kind: "malformed_sse" }
        | { kind: "empty_sse" }
        | { kind: "http_400" };

      type TrialSpec = {
        id: number;
        fault: FaultSpec;
        noise: string;
        faultChunkSeed: number;
        recoverChunkSeed: number;
        mainChunkSeed: number;
        expectRecover: boolean;
      };

      const rng = mulberry32(FUZZ_SEED);
      const retryAfterChoices: Array<string | null> = shuffle(rng, ["1", "2", "0", null]);
      const retryStatuses: Array<503 | 502 | 500 | 429> = shuffle(rng, [503, 502, 500, 429]);
      const baseFaults: FaultSpec[] = [
        ...retryStatuses.map((status, idx) => ({ kind: "http_retry" as const, status, retryAfter: retryAfterChoices[idx]! })),
        { kind: "tcp_drop" },
        { kind: "malformed_sse" },
        { kind: "empty_sse" },
        { kind: "http_400" },
        { kind: "http_retry", status: pick(rng, [503, 502, 500, 429]), retryAfter: pick(rng, ["1", "0", null]) },
        pick<FaultSpec>(rng, [
          { kind: "tcp_drop" },
          { kind: "malformed_sse" },
          { kind: "empty_sse" },
        ]),
      ];
      shuffle(rng, baseFaults);

      const noiseTokens = [
        `${ESC}[31m`,
        `${ESC}]0;pwn\x07`,
        "\r\n",
        "café",
        "中文字",
        "(((",
        ")((",
        SECRET_KEY,
        SECRET_BEARER,
      ];
      const trials: TrialSpec[] = baseFaults.map((fault, id) => {
        const parts: string[] = [SECRET_KEY, SECRET_BEARER, `${ESC}[31m`, "((("];
        const extra = 2 + Math.floor(rng() * 4);
        for (let i = 0; i < extra; i += 1) parts.push(pick(rng, noiseTokens));
        shuffle(rng, parts);
        return {
          id,
          fault,
          noise: parts.join(" "),
          faultChunkSeed: Math.floor(rng() * 0xffffffff) >>> 0,
          recoverChunkSeed: Math.floor(rng() * 0xffffffff) >>> 0,
          mainChunkSeed: Math.floor(rng() * 0xffffffff) >>> 0,
          expectRecover: fault.kind !== "http_400",
        };
      });

      const httpReason = (status: number) =>
        status === 503
          ? "Service Unavailable"
          : status === 502
            ? "Bad Gateway"
            : status === 500
              ? "Internal Server Error"
              : status === 429
                ? "Too Many Requests"
                : "Bad Request";

      async function runTrial(spec: TrialSpec) {
        const home = createIsolatedTestHome();
        const fxHome = join(home, ".fx");
        const workspace = mkdtempSync(join(tmpdir(), `fx-retry-fuzz-${spec.id}-`));
        mkdirSync(fxHome, { recursive: true });
        writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));

        const proxy = await WatchProxy.start();
        const abort = new AbortController();
        const workerFaultSent = deferred();
        const workerReady = deferred();
        const statusQueried = deferred();
        const gatewayErrors: string[] = [];
        const allBodies: string[] = [];
        const sentinel = `RETRY_FUZZ_KEEP_${spec.id}`;
        const expectedWorkerText = `café — 中文字 ${sentinel} … fin`;
        const promptTag = `RETRY_FUZZ_PROMPT_${spec.id}`;

        let workerCalls = 0;
        let mainSeq = 0;
        let statusDuring = "";
        let reportText = "";
        let bodyFailed = false;

        const nextMainReply = (events: object[]): RawReply => {
          mainSeq += 1;
          return {
            raw: rawHttp(200, "OK", { "content-type": "text/event-stream" }, sseBytes(events)),
            chunkSeed: (spec.mainChunkSeed + mainSeq) >>> 0,
          };
        };

        const gateway = await startRawSplitGateway(async (_path, body) => {
          allBodies.push(body);
          const child = subagentName(body);
          if (child === "worker") {
            workerCalls += 1;
            if (workerCalls === 1) {
              const f = spec.fault;
              if (f.kind === "http_retry") {
                const headers: Record<string, string> = { "content-type": "application/json" };
                if (f.retryAfter !== null) headers["retry-after"] = f.retryAfter;
                const payload = Buffer.from(JSON.stringify({ error: { message: `fault ${spec.noise}` } }), "utf8");
                return {
                  raw: rawHttp(f.status, httpReason(f.status), headers, payload),
                  chunkSeed: spec.faultChunkSeed,
                  onDone: () => workerFaultSent.resolve(),
                };
              }
              if (f.kind === "http_400") {
                const payload = Buffer.from(
                  JSON.stringify({ error: { type: "invalid_request_error", message: `refused ${spec.noise}` } }),
                  "utf8",
                );
                return {
                  raw: rawHttp(400, "Bad Request", { "content-type": "application/json" }, payload),
                  chunkSeed: spec.faultChunkSeed,
                  onDone: () => workerFaultSent.resolve(),
                };
              }
              if (f.kind === "tcp_drop") {
                const partial = Buffer.from(
                  `data: {"type":"stream-start","warnings":[]}\n\ndata: {"type":"text-delta","id":"w0","delta":"${spec.noise.replace(/[\x00-\x1f"\\]/g, " ")}`,
                  "utf8",
                );
                const full = rawHttp(200, "OK", { "content-type": "text/event-stream" }, partial, true);
                const cut = Math.max(full.length - 12, 1);
                return {
                  raw: full,
                  chunkSeed: spec.faultChunkSeed,
                  destroyAfterBytes: cut,
                  onDone: () => workerFaultSent.resolve(),
                };
              }
              if (f.kind === "malformed_sse") {
                const bad = Buffer.from(`data: {not-json ${spec.noise}\n\n`, "utf8");
                return {
                  raw: rawHttp(200, "OK", { "content-type": "text/event-stream" }, bad),
                  chunkSeed: spec.faultChunkSeed,
                  onDone: () => workerFaultSent.resolve(),
                };
              }
              return {
                raw: rawHttp(200, "OK", { "content-type": "text/event-stream" }, Buffer.alloc(0)),
                chunkSeed: spec.faultChunkSeed,
                onDone: () => workerFaultSent.resolve(),
              };
            }
            if (!spec.expectRecover) {
              return {
                raw: rawHttp(
                  200,
                  "OK",
                  { "content-type": "text/event-stream" },
                  sseBytes([
                    { type: "text-delta", id: "w_unexp", delta: "UNEXPECTED_RETRY" },
                    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
                  ]),
                ),
                chunkSeed: spec.recoverChunkSeed,
              };
            }
            workerReady.resolve();
            await statusQueried.promise;
            return {
              raw: rawHttp(
                200,
                "OK",
                { "content-type": "text/event-stream" },
                sseBytes([
                  { type: "text-delta", id: `w_${spec.id}`, delta: expectedWorkerText },
                  { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
                ]),
              ),
              chunkSeed: spec.recoverChunkSeed,
            };
          }

          const isMain = promptMessages(body).some(
            (message) => message.role === "user" && stripContextUpdates(partText(message.content)).includes(promptTag),
          );
          if (!isMain) {
            return nextMainReply([
              { type: "text-delta", id: "other", delta: "OTHER" },
              { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
            ]);
          }

          if (latestUserText(body).includes(REPORT_HEAD)) {
            reportText = latestUserText(body);
            statusQueried.resolve();
            return nextMainReply([
              { type: "text-delta", id: `m_rec_${spec.id}`, delta: `RECOVERED ${sentinel}` },
              { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
            ]);
          }
          if (hasToolResult(body, "m_stop")) {
            return nextMainReply([
              { type: "text-delta", id: `m_stop_${spec.id}`, delta: `STOPPED_${spec.id}` },
              { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
            ]);
          }
          if (!hasToolResult(body, "m_w")) {
            return nextMainReply([
              {
                type: "tool-call",
                toolCallId: "m_w",
                toolName: "subagent",
                input: { request: { action: "message", agent: "worker", message: `TASK_${spec.id}` } },
              },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          if (!hasToolResult(body, "m_status")) {
            await workerReady.promise;
            return nextMainReply([
              { type: "tool-call", toolCallId: "m_status", toolName: "subagent", input: { request: { action: "status" } } },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          statusDuring ||= subagentToolResultText(body, "m_status");
          statusQueried.resolve();
          if (!spec.expectRecover && /worker:\s*(waiting for the user|retrying|working)/i.test(statusDuring)) {
            return nextMainReply([
              { type: "tool-call", toolCallId: "m_stop", toolName: "subagent", input: { request: { action: "stop", agent: "worker" } } },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          return nextMainReply([
            { type: "text-delta", id: `m_wait_${spec.id}`, delta: `WAIT_${spec.id}` },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]);
        }, gatewayErrors);

        const watchRecovery = (async () => {
          await workerFaultSent.promise;
          try {
            await waitForCondition(() => workerCalls >= 2 || childRecoveryObserved(fxHome), 6_000, 20, abort.signal);
          } catch {}
          workerReady.resolve();
        })();

        try {
          const result = await runFx(["ask", "--json", "--full-access", "--no-color", promptTag], {
            cwd: workspace,
            timeoutMs: 30_000,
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
              FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
              FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_E2E_DISABLE_DOTENV: "1",
              FX_HERDR: "0",
              NO_COLOR: "1",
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

          const tag = `trial=${spec.id} fault=${JSON.stringify(spec.fault)} status=${JSON.stringify(statusDuring)}`;
          expect(gatewayErrors, tag).toEqual([]);
          expect(proxy.tried, tag).toEqual([]);
          expect(result.timedOut, tag).toBe(false);
          expect(result.code, `${tag}\nstderr=${result.stderr}\nstdout=${result.stdout}`).toBe(0);
          expect(result.stderr, tag).not.toMatch(/panic:|reached unreachable code|SIGSEGV|SIGABRT/i);

          const joinedBodies = allBodies.join("\n");
          for (const probe of SECRET_PROBES) {
            expect(statusDuring, `${tag} status leaked secret`).not.toContain(probe);
            expect(joinedBodies, `${tag} request body leaked secret`).not.toContain(probe);
            expect(result.stdout, `${tag} stdout leaked secret`).not.toContain(probe);
            expect(result.stderr, `${tag} stderr leaked secret`).not.toContain(probe);
          }
          expect(statusDuring, `${tag} status leaked ESC`).not.toContain(ESC);
          expect(result.stdout, `${tag} stdout leaked ESC`).not.toContain(ESC);

          let sawRetrying = false;
          for (const line of statusDuring.split("\n")) {
            if (/worker:\s*retrying\b/i.test(line)) {
              sawRetrying = true;
              expect(hasBalancedParens(line), `${tag} unbalanced parens: ${line}`).toBe(true);
            }
          }

          if (spec.expectRecover) {
            expect(workerCalls, tag).toBeGreaterThanOrEqual(2);
            expect(reportText, `${tag} missing recovered text`).toContain(expectedWorkerText);
            expect(result.stdout, `${tag} missing sentinel`).toContain(sentinel);
          }

          return sawRetrying;
        } catch (err) {
          bodyFailed = true;
          throw err;
        } finally {
          abort.abort();
          workerFaultSent.resolve();
          workerReady.resolve();
          statusQueried.resolve();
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
      }

      const outcomes: boolean[] = [];
      for (let i = 0; i < trials.length; i += 5) {
        const wave = trials.slice(i, i + 5);
        outcomes.push(...(await Promise.all(wave.map(runTrial))));
      }
      expect(outcomes.filter(Boolean).length).toBeGreaterThanOrEqual(5);
    },
    TIMEOUT_MS,
  );
});
