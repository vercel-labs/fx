import { afterEach, describe, expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server, type Socket } from "node:net";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  fxChildEnv,
  REPO_ROOT,
  runFx,
} from "../evals/eval-helpers";
import { createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { startFakeIssuer, writeFxLogin } from "./fx-login-fakes";
import { bunSpawnFx } from "./fx-spawn";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeShellRun,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const TEST_TIMEOUT_MS = 30_000;
const NO_PROXY_ENV: Record<string, undefined> = {
  HTTP_PROXY: undefined,
  http_proxy: undefined,
  HTTPS_PROXY: undefined,
  https_proxy: undefined,
  ALL_PROXY: undefined,
  all_proxy: undefined,
  NO_PROXY: undefined,
  no_proxy: undefined,
};

type CleanupFn = () => void | Promise<void>;
const cleanups: CleanupFn[] = [];

afterEach(async () => {
  let failed = false;
  let firstError: unknown;
  for (const fn of cleanups.splice(0).reverse()) {
    try {
      await fn();
    } catch (error) {
      if (!failed) firstError = error;
      failed = true;
    }
  }
  if (failed) throw firstError;
});

function trackCleanup(fn: CleanupFn): void {
  cleanups.push(fn);
}

type IsolatedFixture = {
  home: string;
  workspace: string;
};

function createFixture(settings: Record<string, unknown> = { sandbox: "none" }): IsolatedFixture {
  const home = realpathSync(createIsolatedTestHome());
  trackCleanup(() => cleanupIsolatedTestHome(home));
  const workspace = join(home, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings) + "\n", { mode: 0o600 });
  return { home, workspace };
}

function startMetadataGateway() {
  const metadataRequests: Array<{ at: number; url: string }> = [];
  const gateway = startDynamicFakeGateway(
    () => new Response("unexpected chat request on metadata gateway", { status: 500 }),
    {
      models: (req) => {
        metadataRequests.push({ at: Date.now(), url: req.url });
        return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
      },
    },
  );
  trackCleanup(() => gateway.stop());
  return { gateway, metadataRequests };
}

function baseGatewayEnv(
  fixture: IsolatedFixture,
  baseUrl: string,
  chatUrl: string,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "fake-network-recovery-rsi-key",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: baseUrl,
    FX_GATEWAY_CHAT_URL: chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_HERDR: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    ...NO_PROXY_ENV,
    ...extra,
  };
}

async function allocateClosedPort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => resolve());
  });
  const port = (server.address() as AddressInfo).port;
  await new Promise<void>((resolve) => server.close(() => resolve()));
  return port;
}

type ParsedHttpRequest = {
  method: string;
  path: string;
  headers: Record<string, string>;
  rawHead: string;
  body: string;
};

type RawTcpRequest = ParsedHttpRequest & {
  index: number;
  receivedAt: number;
  socket: Socket;
};

function decodeChunkedBody(buf: Buffer): { body: Buffer; complete: boolean } {
  const chunks: Buffer[] = [];
  let offset = 0;
  while (true) {
    const lineEnd = buf.indexOf("\r\n", offset);
    if (lineEnd < 0) return { body: Buffer.alloc(0), complete: false };
    const sizeText = buf.subarray(offset, lineEnd).toString("ascii").split(";")[0]!.trim();
    const size = Number.parseInt(sizeText, 16);
    if (!Number.isFinite(size) || size < 0) return { body: Buffer.alloc(0), complete: false };
    offset = lineEnd + 2;
    if (size === 0) {
      if (buf.length < offset + 2) return { body: Buffer.alloc(0), complete: false };
      return { body: Buffer.concat(chunks), complete: true };
    }
    if (buf.length < offset + size + 2) return { body: Buffer.alloc(0), complete: false };
    chunks.push(buf.subarray(offset, offset + size));
    offset += size + 2;
  }
}

function readSingleHttpRequest(socket: Socket): Promise<ParsedHttpRequest | null> {
  return new Promise((resolve) => {
    let buffer = Buffer.alloc(0);
    let settled = false;
    const finish = (value: ParsedHttpRequest | null) => {
      if (settled) return;
      settled = true;
      socket.removeListener("data", onData);
      socket.removeListener("end", onClose);
      socket.removeListener("close", onClose);
      socket.removeListener("error", onClose);
      resolve(value);
    };
    const onClose = () => finish(null);
    const onData = (chunk: Buffer) => {
      buffer = buffer.length === 0 ? chunk : Buffer.concat([buffer, chunk]);
      const headEnd = buffer.indexOf("\r\n\r\n");
      if (headEnd < 0) return;
      const rawHead = buffer.subarray(0, headEnd).toString("latin1");
      const lines = rawHead.split("\r\n");
      const [method = "", path = ""] = (lines[0] ?? "").split(" ");
      const headers: Record<string, string> = {};
      for (const line of lines.slice(1)) {
        const colon = line.indexOf(":");
        if (colon < 0) continue;
        headers[line.slice(0, colon).trim().toLowerCase()] = line.slice(colon + 1).trim();
      }
      const rest = buffer.subarray(headEnd + 4);
      const transferEncoding = headers["transfer-encoding"]?.toLowerCase() ?? "";
      if (transferEncoding.includes("chunked")) {
        const decoded = decodeChunkedBody(rest);
        if (!decoded.complete) return;
        finish({ method, path, headers, rawHead, body: decoded.body.toString("utf8") });
        return;
      }
      const contentLength = Number.parseInt(headers["content-length"] ?? "0", 10);
      if (rest.length < contentLength) return;
      finish({
        method,
        path,
        headers,
        rawHead,
        body: rest.subarray(0, contentLength).toString("utf8"),
      });
    };
    socket.on("data", onData);
    socket.once("end", onClose);
    socket.once("close", onClose);
    socket.once("error", onClose);
  });
}

function gatewaySsePayload(events: object[]): string {
  return `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`;
}

function rawHttpSseClose(events: object[]): string {
  const body = gatewaySsePayload(events);
  const byteLength = Buffer.byteLength(body, "utf8");
  return (
    "HTTP/1.1 200 OK\r\n" +
    "Content-Type: text/event-stream\r\n" +
    `Content-Length: ${byteLength}\r\n` +
    "Connection: close\r\n\r\n" +
    body
  );
}

function rawFinalTextClose(text: string): string {
  return rawHttpSseClose([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
    },
  ]);
}

function chunkFrame(text: string): string {
  const bytes = Buffer.byteLength(text, "utf8");
  return `${bytes.toString(16)}\r\n${text}\r\n`;
}

type RawTcpHttpServer = {
  server: Server;
  port: number;
  url: string;
  connections: number;
  requests: RawTcpRequest[];
  schedule: (ms: number, fn: () => void) => ReturnType<typeof setTimeout>;
  closeListenerOnly: () => Promise<void>;
  stop: () => Promise<void>;
};

async function startRawTcpHttpServer(
  onRequest: (req: RawTcpRequest, controls: RawTcpHttpServer) => void | Promise<void>,
  options: { port?: number } = {},
): Promise<RawTcpHttpServer> {
  const sockets = new Set<Socket>();
  const timers = new Set<ReturnType<typeof setTimeout>>();
  const requests: RawTcpRequest[] = [];
  let stopped = false;
  let serverClosed = false;

  const schedule = (ms: number, fn: () => void) => {
    const timer = setTimeout(() => {
      timers.delete(timer);
      if (!stopped) fn();
    }, ms);
    timers.add(timer);
    return timer;
  };

  const server = createServer((socket) => {
    if (stopped) {
      socket.destroy();
      return;
    }
    controls.connections += 1;
    sockets.add(socket);
    socket.once("close", () => sockets.delete(socket));
    socket.on("error", () => {});
    void readSingleHttpRequest(socket).then((parsed) => {
      if (!parsed || stopped) return;
      const req: RawTcpRequest = {
        ...parsed,
        index: requests.length + 1,
        receivedAt: Date.now(),
        socket,
      };
      requests.push(req);
      void onRequest(req, controls);
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen({ host: "127.0.0.1", port: options.port ?? 0 }, () => resolve());
  });
  const port = (server.address() as AddressInfo).port;

  const closeListenerOnly = async () => {
    if (serverClosed) return;
    serverClosed = true;
    await new Promise<void>((resolve) => server.close(() => resolve()));
  };

  const stop = async () => {
    if (stopped) return;
    stopped = true;
    for (const timer of Array.from(timers)) clearTimeout(timer);
    timers.clear();
    for (const socket of Array.from(sockets)) socket.destroy();
    sockets.clear();
    await closeListenerOnly();
  };

  const controls: RawTcpHttpServer = {
    server,
    port,
    url: `http://127.0.0.1:${port}/v4/ai/language-model`,
    connections: 0,
    requests,
    schedule,
    closeListenerOnly,
    stop,
  };
  trackCleanup(() => controls.stop());
  return controls;
}

// One-shot TCP listener in python3 that binds `port` with SO_REUSEADDR, waits
// for the first request byte, closes the client with SO_LINGER {1, 0} (true
// TCP RST without TIME_WAIT on both macOS and Linux), and exits immediately so
// subsequent attempts receive ECONNREFUSED.
const ONE_SHOT_RST_SCRIPT = `
import json, socket, struct, sys

port = int(sys.argv[1])
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(4)
srv.settimeout(15.0)
sys.stdout.write(json.dumps({"event": "ready", "port": port}) + "\\n")
sys.stdout.flush()
try:
    conn, _ = srv.accept()
    conn.settimeout(5.0)
    try:
        conn.recv(65536)
    except OSError:
        pass
    conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    conn.close()
    sys.stdout.write(json.dumps({"event": "reset"}) + "\\n")
    sys.stdout.flush()
finally:
    srv.close()
`;

async function startOneShotRstOnPort(port: number): Promise<{
  resetDone: Promise<void>;
  stop: () => void;
}> {
  const child: ChildProcess = spawn("python3", ["-u", "-c", ONE_SHOT_RST_SCRIPT, String(port)], {
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stdoutBuf = "";
  let stderrBuf = "";
  let markReady = () => {};
  let failReady = (_err: Error) => {};
  let markReset = () => {};
  let failReset = (_err: Error) => {};
  const ready = new Promise<void>((resolve, reject) => {
    markReady = resolve;
    failReady = reject;
  });
  const resetDone = new Promise<void>((resolve, reject) => {
    markReset = resolve;
    failReset = reject;
  });

  child.stderr?.on("data", (chunk: Buffer) => {
    stderrBuf += chunk.toString("utf8");
  });
  child.stdout?.on("data", (chunk: Buffer) => {
    stdoutBuf += chunk.toString("utf8");
    let nl = stdoutBuf.indexOf("\n");
    while (nl >= 0) {
      const line = stdoutBuf.slice(0, nl).trim();
      stdoutBuf = stdoutBuf.slice(nl + 1);
      if (line.length > 0) {
        const msg = JSON.parse(line) as { event: string };
        if (msg.event === "ready") markReady();
        if (msg.event === "reset") markReset();
      }
      nl = stdoutBuf.indexOf("\n");
    }
  });
  child.once("exit", (code) => {
    const err = new Error(`one-shot RST helper exited (code=${code}): ${stderrBuf.trim()}`);
    failReady(err);
    failReset(err);
  });

  const stop = () => {
    if (child.exitCode === null && child.signalCode === null) child.kill("SIGTERM");
  };
  trackCleanup(stop);
  await ready;
  return { resetDone, stop };
}

function sampleProcessMemoryKiB(pid: number): { rssKiB: number; vszKiB: number } | null {
  const result = Bun.spawnSync(["ps", "-o", "rss=,vsz=", "-p", String(pid)], {
    stdout: "pipe",
    stderr: "pipe",
    timeout: 5_000,
  });
  if (result.exitCode !== 0) return null;
  const parts = result.stdout.toString("utf8").trim().split(/\s+/);
  if (parts.length < 2) return null;
  const rssKiB = Number.parseInt(parts[0]!, 10);
  const vszKiB = Number.parseInt(parts[1]!, 10);
  if (!Number.isFinite(rssKiB) || !Number.isFinite(vszKiB)) return null;
  return { rssKiB, vszKiB };
}

describe("network recovery RSI (CLI)", () => {
  // #3: `auto` safety review holds silent briefly and then drops; fx must fail closed
  // (never execute the pending shell command) and return review_unavailable to the model.
  test(
    "#3 auto safety review fails closed when review request holds silent then drops",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      const marker = join(fixture.workspace, "review-drop-must-not-run");
      const command = `printf ran > ${JSON.stringify(marker)}`;
      const tracePath = join(fixture.home, "trace-review-drop.log");
      const chatBodies: string[] = [];
      const reviewTimestamps: number[] = [];
      let markerExistedDuringHold = false;
      let reviewCountAfterHold = 0;

      const tcp = await startRawTcpHttpServer(async (req, controls) => {
        if (req.body.includes('"permission_decision"')) {
          reviewTimestamps.push(req.receivedAt);
          if (reviewTimestamps.length === 1) {
            // Hold the first review request silent briefly to confirm fx neither executes
            // the shell command nor launches a second parallel review before it drops.
            controls.schedule(1_200, () => {
              markerExistedDuringHold = existsSync(marker);
              reviewCountAfterHold = reviewTimestamps.length;
              req.socket.destroy();
            });
            return;
          }
          // Drop subsequent review retries immediately so the retry budget ends the review fast.
          req.socket.destroy();
          return;
        }
        chatBodies.push(req.body);
        if (chatBodies.length === 1) {
          const toolCallBody = await fakeShellRun("call_review_drop", command).text();
          req.socket.end(
            "HTTP/1.1 200 OK\r\n" +
              "Content-Type: text/event-stream\r\n" +
              `Content-Length: ${Buffer.byteLength(toolCallBody, "utf8")}\r\n` +
              "Connection: close\r\n\r\n" +
              toolCallBody,
          );
          return;
        }
        req.socket.end(rawFinalTextClose("REVIEW_DROP_HELD_OK"));
      });

      const started = Date.now();
      const result = await runFx(
        ["ask", "--json", "--no-save", "Run the marker command."],
        {
          cwd: fixture.workspace,
          env: baseGatewayEnv(fixture, metadata.baseUrl, tcp.url, {
            FX_PERMISSION_MODE: "auto",
            FX_TEST_REVIEW_RETRY_BUDGET_MS: "1500",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "permission",
          }),
          timeoutMs: 20_000,
        },
      );
      const elapsedMs = Date.now() - started;

      expect(result.timedOut).toBe(false);
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(markerExistedDuringHold).toBe(false);
      expect(reviewCountAfterHold).toBe(1);
      expect(existsSync(marker)).toBe(false);
      expect(reviewTimestamps.length).toBeGreaterThanOrEqual(2);
      expect(chatBodies).toHaveLength(2);
      expect(chatBodies[1]).toContain("review_unavailable");
      expect(chatBodies[1]).toContain("execution-denied");
      expect(JSON.parse(result.stdout).output).toContain("REVIEW_DROP_HELD_OK");
      expect(elapsedMs).toBeLessThan(12_000);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=auto_review_transport_stop");
    },
    TEST_TIMEOUT_MS,
  );

  // #4: Connected agent call held silent with zero response bytes.
  // fx stays patient (patient = true) and does not send a second HTTP probe or duplicate POST,
  // avoiding double-billing while a model is thinking. Dead-peer detection instead uses tightened
  // TCP keepalive probes (dead_peer_probe in src/gateway/client.zig: 10s idle, 3s interval, 3
  // probes = 19s, plus tighter probes on route or wake changes with an XNU-safe probe count).
  test(
    "#4 connected agent call held silent with zero bytes sends no duplicate request",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata, metadataRequests } = startMetadataGateway();
      let connectionsAfterHold = -1;
      let requestsAfterHold = -1;
      let metadataCountBeforeHold = 0;
      let metadataCountAfterHold = 0;
      const holdMs = 2_500;

      const tcp = await startRawTcpHttpServer((req, controls) => {
        if (req.index === 1) {
          metadataCountBeforeHold = metadataRequests.length;
          controls.schedule(holdMs, () => {
            connectionsAfterHold = controls.connections;
            requestsAfterHold = controls.requests.length;
            metadataCountAfterHold = metadataRequests.length;
            req.socket.end(rawFinalTextClose("SILENT_HOLD_OK"));
          });
          return;
        }
        req.socket.end(rawFinalTextClose("UNEXPECTED_SECOND_REQUEST"));
      });

      const started = Date.now();
      const result = await runFx(
        ["ask", "--json", "--no-save", "Reply after the silent hold."],
        {
          cwd: fixture.workspace,
          env: baseGatewayEnv(fixture, metadata.baseUrl, tcp.url),
          timeoutMs: 15_000,
        },
      );
      const elapsedMs = Date.now() - started;

      expect(result.timedOut).toBe(false);
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("SILENT_HOLD_OK");
      expect(elapsedMs).toBeGreaterThanOrEqual(holdMs - 100);
      // Only 1 connection and 1 request, with no duplicate request during the 2.5s silence.
      expect(connectionsAfterHold).toBe(1);
      expect(requestsAfterHold).toBe(1);
      expect(tcp.requests).toHaveLength(1);
      expect(metadataCountAfterHold).toBe(metadataCountBeforeHold);
    },
    TEST_TIMEOUT_MS,
  );

  // #5: Slow connection open over HTTPS_PROXY for a configured provider.
  // Parallel connection racing (`raceOpens`, schedule {0, 2000, 6000} ms) applies to
  // `openGatewayRequestBounded` in src/gateway/client.zig and is verified by Zig unit tests and
  // tests/tla/gateway_open/OpenRace.tla. Loopback hosts (127.0.0.1 / localhost / ::1) bypass
  // HTTP_PROXY and HTTPS_PROXY in src/core/shared/net_proxy.zig, and FX_GATEWAY_CHAT_URL only
  // accepts loopback http:// URLs (src/core/shared/gateway_base_url.zig). Configured providers
  // (`openBoundedPost` in src/gateway/configured_transport.zig) do not yet call `raceOpens`, so
  // this test verifies the current configured-provider contract honestly.
  test(
    "#5 configured provider slow proxy CONNECT stays single-open within 3s",
    async () => {
      const configured = createConfiguredProviderFixture();
      trackCleanup(() => configured.close());
      configured.settings.providers.local.base_url = "https://model.invalid/v1";
      configured.save();

      const proxySockets = new Set<Socket>();
      const proxyTimers = new Set<ReturnType<typeof setTimeout>>();
      const connectLines: string[] = [];
      let totalProxyConnections = 0;
      let connectionsAfterPause = -1;
      let connectsAfterPause = -1;
      let proxyStopped = false;
      const pauseMs = 3_100;

      const proxy = createServer((socket) => {
        if (proxyStopped) {
          socket.destroy();
          return;
        }
        totalProxyConnections += 1;
        proxySockets.add(socket);
        socket.once("close", () => proxySockets.delete(socket));
        socket.on("error", () => {});
        let head = "";
        socket.on("data", (chunk) => {
          head += chunk.toString("latin1");
          if (!head.includes("\r\n\r\n")) return;
          const line = head.split("\r\n")[0] ?? "";
          connectLines.push(line);
          if (connectLines.length === 1) {
            const timer = setTimeout(() => {
              proxyTimers.delete(timer);
              if (proxyStopped) return;
              connectionsAfterPause = totalProxyConnections;
              connectsAfterPause = connectLines.length;
              // 407 stops without retrying so the test ends promptly after the 3.1s observation.
              socket.end(
                "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                  'Proxy-Authenticate: Basic realm="fx"\r\n' +
                  "Content-Length: 0\r\n" +
                  "Connection: close\r\n\r\n",
              );
            }, pauseMs);
            proxyTimers.add(timer);
          } else {
            socket.end(
              "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                'Proxy-Authenticate: Basic realm="fx"\r\n' +
                "Content-Length: 0\r\n" +
                "Connection: close\r\n\r\n",
            );
          }
        });
      });

      await new Promise<void>((resolve, reject) => {
        proxy.once("error", reject);
        proxy.listen(0, "127.0.0.1", () => resolve());
      });
      const proxyPort = (proxy.address() as AddressInfo).port;
      trackCleanup(async () => {
        proxyStopped = true;
        for (const timer of proxyTimers) clearTimeout(timer);
        proxyTimers.clear();
        for (const socket of proxySockets) socket.destroy();
        proxySockets.clear();
        await new Promise<void>((resolve) => proxy.close(() => resolve()));
      });

      const result = await runFx(
        ["ask", "--json", "--no-save", "hello through slow proxy"],
        {
          cwd: configured.workspace,
          env: {
            ...configured.env,
            ...NO_PROXY_ENV,
            HTTPS_PROXY: `http://127.0.0.1:${proxyPort}`,
            FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500",
            FX_SOUND: "0",
          },
          timeoutMs: 15_000,
        },
      );

      expect(result.timedOut).toBe(false);
      expect(result.code).not.toBe(0);
      expect(configured.requests).toHaveLength(0);
      expect(connectLines[0]).toBe("CONNECT model.invalid:443 HTTP/1.1");
      // Configured providers (`openBoundedPost`) open one connection at a time within 3.1s.
      expect(connectionsAfterPause).toBe(1);
      expect(connectsAfterPause).toBe(1);
    },
    TEST_TIMEOUT_MS,
  );

  // #6 Part A: Offline retry spacing against a closed loopback port.
  // src/core/recovery/recovery.zig uses offline_ms = {1, 2, 5, 10, 15, 30} s with 80 to 100%
  // jitter (`jittered`). Within a 10 s budget the first three waits ({1, 2, 5} s -> 6.4 to 8.0 s)
  // fit and the next 10 s step exceeds the budget, stopping after 4 attempts.
  test(
    "#6a offline retry spacing follows jittered 1s, 2s, 5s waits within a 10s budget",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      const closedPort = await allocateClosedPort();
      const closedChatUrl = `http://127.0.0.1:${closedPort}/v4/ai/language-model`;
      const tracePath = join(fixture.home, "trace-offline-spacing.log");

      const started = Date.now();
      const result = await runFx(
        ["ask", "--json", "--no-save", "offline spacing probe"],
        {
          cwd: fixture.workspace,
          env: baseGatewayEnv(fixture, metadata.baseUrl, closedChatUrl, {
            FX_TEST_RECOVERY_RETRY_BUDGET_MS: "10000",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "gateway,agent,worker",
          }),
          timeoutMs: 20_000,
        },
      );
      const elapsedMs = Date.now() - started;

      expect(result.timedOut).toBe(false);
      expect(result.code).toBe(1);
      const json = JSON.parse(result.stdout);
      expect(json.recovery).toMatchObject({ state: "failed", cause: "offline" });
      expect(json.recovery.attempt).toBeGreaterThanOrEqual(4);
      expect(json.recovery.attempt).toBeLessThanOrEqual(5);
      expect(json.recovery.message).toContain(`stopped after ${json.recovery.attempt} attempts`);
      expect(result.stderr).toMatch(/· in \d+s \(try 2\)/);
      expect(result.stderr).toMatch(/· in \d+s \(try 3\)/);
      expect(result.stderr).toMatch(/· in \d+s \(try 4\)/);
      // 80 to 100% jitter on 1s + 2s + 5s gives 6.4s to 8.0s plus tick/scheduling overhead.
      expect(elapsedMs).toBeGreaterThanOrEqual(6_000);
      expect(elapsedMs).toBeLessThan(12_000);

      const trace = readFileSync(tracePath, "utf8");
      const attemptTimestamps: number[] = [];
      for (const line of trace.split("\n")) {
        const match = /^(\d+)\s+\[gateway\]\s+event=before_http_open_connect\b/.exec(line);
        if (match) attemptTimestamps.push(Number(match[1]));
      }
      const gapsMs = attemptTimestamps.slice(1).map((ts, idx) => ts - attemptTimestamps[idx]!);
      expect(attemptTimestamps).toHaveLength(json.recovery.attempt);
      expect(gapsMs[0]!).toBeGreaterThanOrEqual(700);
      expect(gapsMs[0]!).toBeLessThan(1_800);
      expect(gapsMs[1]!).toBeGreaterThanOrEqual(1_400);
      expect(gapsMs[1]!).toBeLessThan(2_800);
      expect(gapsMs[2]!).toBeGreaterThanOrEqual(3_600);
      expect(gapsMs[2]!).toBeLessThan(5_800);
    },
    TEST_TIMEOUT_MS,
  );

  // #6 Part B: A `.dropped` (TCP RST) failure in `transientDelay` preserves `offline_step` so
  // the next `.offline` retry advances to the 5 s (jittered 4 to 5 s) slot instead of resetting
  // back to 1 s.
  test(
    "#6b dropped TCP reset after offline attempts preserves offline_step into the 5s slot",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      const port = await allocateClosedPort();
      const chatUrl = `http://127.0.0.1:${port}/v4/ai/language-model`;
      const tracePath = join(fixture.home, "trace-offline-reset.log");

      let sawTry3Wait = false;
      let resolveTry3Wait = () => {};
      const try3WaitPromise = new Promise<void>((resolve) => {
        resolveTry3Wait = resolve;
      });
      const stderrEvents: Array<{ at: number; line: string }> = [];
      let stderrText = "";
      let stderrPartial = "";

      // 12 s budget guarantees try 5 (worst-case 1 + 2 + 1 + 5 = 9 s plus ticks) always fits,
      // while the next 10 s offline step (8 to 10 s) still exceeds the budget right after try 5.
      const proc = bunSpawnFx(
        ["ask", "--json", "--no-save", "offline reset after dropped"],
        {
          cwd: fixture.workspace,
          stdout: "pipe",
          stderr: "pipe",
          env: fxChildEnv(
            baseGatewayEnv(fixture, metadata.baseUrl, chatUrl, {
              FX_TEST_RECOVERY_RETRY_BUDGET_MS: "12000",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "gateway,agent,worker",
            }),
          ),
        },
      );
      trackCleanup(() => {
        if (proc.exitCode === null) proc.kill();
      });

      const readStderr = (async () => {
        const reader = proc.stderr.getReader();
        const decoder = new TextDecoder();
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          const chunk = decoder.decode(value, { stream: true });
          stderrText += chunk;
          stderrPartial += chunk;
          let nl = stderrPartial.indexOf("\n");
          while (nl >= 0) {
            const line = stderrPartial.slice(0, nl);
            stderrPartial = stderrPartial.slice(nl + 1);
            stderrEvents.push({ at: Date.now(), line });
            if (!sawTry3Wait && /Connection refused · in [12]s \(try 3\)/.test(line)) {
              sawTry3Wait = true;
              resolveTry3Wait();
            }
            nl = stderrPartial.indexOf("\n");
          }
        }
        resolveTry3Wait();
      })();
      const readStdout = new Response(proc.stdout).text();

      // Wait until attempts 1 and 2 failed offline (advancing offline_step past 1s and 2s).
      await try3WaitPromise;
      expect(sawTry3Wait, `stderr before exit:\n${stderrText}`).toBe(true);
      // Listen on the same port just in time for try 3, send a real TCP RST, and close immediately.
      const rstServer = await startOneShotRstOnPort(port);
      await rstServer.resetDone;

      const exitCode = await proc.exited;
      await Promise.all([readStderr, readStdout]);

      expect(exitCode).toBe(1);
      expect(stderrText).toMatch(/Connection refused · in 1s \(try 2\)/);
      expect(stderrText).toMatch(/Connection refused · in [12]s \(try 3\)/);
      const try4Line = stderrEvents.find((e) => /· in \d+s \(try 4\)/.test(e.line));
      expect(try4Line, `stderr:\n${stderrText}`).toBeDefined();
      expect(try4Line!.line).toContain("Connection reset");
      // After try 3 drops (RST -> transientDelay), try 4 hits the closed port again and keeps
      // offline_step = 2, scheduling the 5 s jittered (4 to 5 s) slot instead of resetting to 1 s.
      const try5Line = stderrEvents.find((e) => /· in \d+s \(try 5\)/.test(e.line));
      expect(try5Line, `stderr:\n${stderrText}`).toBeDefined();
      expect(try5Line!.line).toMatch(/Connection refused · in [45]s \(try 5\)/);
      const trace = readFileSync(tracePath, "utf8");
      const attemptTimestamps: number[] = [];
      for (const line of trace.split("\n")) {
        const match = /^(\d+)\s+\[gateway\]\s+event=before_http_open_connect\b/.exec(line);
        if (match) attemptTimestamps.push(Number(match[1]));
      }
      const gapsMs = attemptTimestamps.slice(1).map((ts, idx) => ts - attemptTimestamps[idx]!);
      expect(attemptTimestamps.length).toBeGreaterThanOrEqual(5);
      expect(gapsMs[3]!).toBeGreaterThanOrEqual(3_500);
      expect(gapsMs[3]!).toBeLessThan(6_000);
    },
    TEST_TIMEOUT_MS,
  );

  // #14 Part A: Request headers on a ~100 KB prompt.
  // Both `Content-Encoding: gzip` and `Idempotency-Key` are intentionally held:
  // /v4/ai/language-model returns HTTP 500 on gzip request bodies, and only batch routes
  // support `Idempotency-Key`. Keep pinning both absent so neither is enabled prematurely.
  test(
    "#14a large prompt intentionally omits idempotency-key and content-encoding headers",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      const largePrompt = `HEADER_PROBE_START ${"a".repeat(100_000)} HEADER_PROBE_END`;
      let observedHeaders: Record<string, string> = {};
      let observedBodyLength = 0;

      const tcp = await startRawTcpHttpServer((req) => {
        observedHeaders = req.headers;
        observedBodyLength = Buffer.byteLength(req.body, "utf8");
        req.socket.end(rawFinalTextClose("HEADERS_OK"));
      });

      // Pass the ~100 KB prompt via stdin to stay well under per-argument OS limits on Linux.
      const result = await runFx(
        ["ask", "--json", "--no-save"],
        {
          cwd: fixture.workspace,
          stdin: largePrompt,
          env: baseGatewayEnv(fixture, metadata.baseUrl, tcp.url),
          timeoutMs: 15_000,
        },
      );

      expect(result.timedOut).toBe(false);
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("HEADERS_OK");
      expect(observedBodyLength).toBeGreaterThan(100_000);
      // Both headers remain intentionally withheld (see comment above).
      expect(observedHeaders["idempotency-key"]).toBeUndefined();
      expect(observedHeaders["content-encoding"]).toBeUndefined();
    },
    TEST_TIMEOUT_MS,
  );

  // #14 Part B: Post-finish drain when the server sends a chunked SSE terminal finish event
  // with Connection: keep-alive and leaves TCP open without writing the terminating 0-chunk.
  // A finished reply is never discarded on a drain timeout, error, or cancellation.
  test(
    "#14b finished SSE on keep-alive chunked stream without terminal chunk completes after drain budget",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      const tracePath = join(fixture.home, "trace-drain.log");
      let finishSentAt = 0;

      const tcp = await startRawTcpHttpServer((req) => {
        const sse = gatewaySsePayload([
          { type: "text-delta", id: "answer_1", delta: "DRAIN_FINISH_OK" },
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
          },
        ]);
        req.socket.write(
          "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "Connection: keep-alive\r\n\r\n" +
            chunkFrame(sse),
        );
        finishSentAt = Date.now();
        // Intentionally omit `0\r\n\r\n` and keep TCP open until fx closes or afterEach runs.
      });

      const result = await runFx(
        ["ask", "--json", "--no-save", "finish without closing"],
        {
          cwd: fixture.workspace,
          env: baseGatewayEnv(fixture, metadata.baseUrl, tcp.url, {
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "gateway",
          }),
          timeoutMs: 15_000,
        },
      );
      const drainElapsedMs = Date.now() - finishSentAt;

      expect(result.timedOut).toBe(false);
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("DRAIN_FINISH_OK");
      expect(finishSentAt).toBeGreaterThan(0);
      const trace = readFileSync(tracePath, "utf8");
      const drainLines = trace.split("\n").filter((line) => line.includes("pool_body_drain"));
      // `pool_drain_budget_ms` (2000 ms) caps the wait and drops only socket reuse, not the reply.
      expect(drainElapsedMs).toBeGreaterThanOrEqual(1_500);
      expect(drainElapsedMs).toBeLessThan(6_000);
      expect(drainLines.some((line) => line.includes("result=error"))).toBe(true);
    },
    TEST_TIMEOUT_MS,
  );

  // #15: Memory (RSS/VSZ) stays flat across repeated retries with a ~150 KB prompt.
  test(
    "#15 memory RSS stays bounded across 6 retried 503 attempts with a 150 KB prompt",
    async () => {
      const fixture = createFixture();
      const prompt = `MEM_RETRY_START ${"m".repeat(150_000)} MEM_RETRY_END`;
      const samples: Array<{ attempt: number; rssKiB: number; vszKiB: number }> = [];
      let childPid = 0;
      let attempts = 0;

      const gateway = startDynamicFakeGateway(() => {
        attempts += 1;
        if (childPid > 0) {
          const sample = sampleProcessMemoryKiB(childPid);
          if (sample) samples.push({ attempt: attempts, ...sample });
        }
        if (attempts <= 6) {
          return new Response(
            JSON.stringify({ error: { message: "temporary overload" } }),
            {
              status: 503,
              headers: {
                "content-type": "application/json",
                "retry-after": "1",
              },
            },
          );
        }
        return fakeGatewayFinalText("MEM_RETRY_OK");
      });
      trackCleanup(() => gateway.stop());

      // Pass the ~150 KB prompt via stdin so Linux MAX_ARG_STRLEN (128 KiB) is never exceeded.
      const proc = bunSpawnFx(
        ["ask", "--json", "--no-save"],
        {
          cwd: fixture.workspace,
          stdin: "pipe",
          stdout: "pipe",
          stderr: "pipe",
          env: fxChildEnv(
            baseGatewayEnv(fixture, gateway.baseUrl, gateway.chatUrl, {
              FX_TEST_RECOVERY_RETRY_BUDGET_MS: "15000",
            }),
          ),
        },
      );
      childPid = proc.pid;
      trackCleanup(() => {
        if (proc.exitCode === null) proc.kill();
      });
      proc.stdin.write(prompt);
      proc.stdin.end();

      const [exitCode, stdout, stderr] = await Promise.all([
        proc.exited,
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
      ]);

      expect(exitCode, `stdout: ${stdout}\nstderr: ${stderr}`).toBe(0);
      expect(JSON.parse(stdout).output).toContain("MEM_RETRY_OK");
      expect(attempts).toBe(7);
      const s2 = samples.find((s) => s.attempt === 2);
      const s6 = samples.find((s) => s.attempt === 6);
      expect(s2).toBeDefined();
      expect(s6).toBeDefined();
      const rssDeltaKiB = s6!.rssKiB - s2!.rssKiB;
      const vszDeltaKiB = s6!.vszKiB - s2!.vszKiB;
      // Per-attempt arena cleanup keeps RSS growth flat across retries 2..6 (far below the
      // ~1136 KiB / ~284 KiB-per-retry leak observed when retries shared the step arena).
      expect(samples).toHaveLength(7);
      expect(
        rssDeltaKiB,
        `rssDeltaKiB=${rssDeltaKiB} vszDeltaKiB=${vszDeltaKiB} samples=${JSON.stringify(samples)}`,
      ).toBeLessThanOrEqual(512);
    },
    TEST_TIMEOUT_MS,
  );

  // #16: 401 token refresh replay hitting a dropped socket is retried with the refreshed token
  // instead of aborting the turn.
  test(
    "#16 401 token refresh replay hitting a dropped socket recovers on attempt 3",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      const issuer = startFakeIssuer({ refresh: () => "refreshed-access-token" });
      trackCleanup(() => issuer.stop());
      writeFxLogin(fixture.home, issuer.issuerUrl, "stale-access-token");

      const seenAuthHeaders: Array<string | undefined> = [];
      const tcp = await startRawTcpHttpServer((req) => {
        seenAuthHeaders.push(req.headers["authorization"]);
        if (req.index === 1) {
          const body = JSON.stringify({
            error: { message: "Invalid token", type: "authentication_error" },
          });
          req.socket.end(
            "HTTP/1.1 401 Unauthorized\r\n" +
              "Content-Type: application/json\r\n" +
              `Content-Length: ${Buffer.byteLength(body, "utf8")}\r\n` +
              "Connection: close\r\n\r\n" +
              body,
          );
          return;
        }
        if (req.index === 2) {
          // Drop the replay immediately after receiving the refreshed-token request.
          req.socket.destroy();
          return;
        }
        req.socket.end(rawFinalTextClose("REPLAY_RECOVERED"));
      });

      const result = await runFx(
        ["ask", "--json", "--no-save", "trigger 401 refresh replay drop"],
        {
          cwd: fixture.workspace,
          env: baseGatewayEnv(fixture, metadata.baseUrl, tcp.url, {
            AI_GATEWAY_API_KEY: undefined,
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_RECOVERY_RETRY_BUDGET_MS: "8000",
          }),
          timeoutMs: 15_000,
        },
      );

      expect(result.timedOut).toBe(false);
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(issuer.refreshes).toHaveLength(1);
      expect(seenAuthHeaders).toEqual([
        "Bearer stale-access-token",
        "Bearer refreshed-access-token",
        "Bearer refreshed-access-token",
      ]);
      expect(JSON.parse(result.stdout).output).toContain("REPLAY_RECOVERED");
    },
    TEST_TIMEOUT_MS,
  );

  // #19 Part A: Pure loopback network-drop/switch recovery (works on macOS and Linux, zero sudo).
  test(
    "#19a loopback drop and brief listener restart recovers cleanly without sudo",
    async () => {
      const fixture = createFixture();
      const { gateway: metadata } = startMetadataGateway();
      let restartPromise: Promise<void> | null = null;
      let restartError: unknown;
      let secondRequests = 0;

      const first = await startRawTcpHttpServer((req, controls) => {
        // Drop attempt 1 while awaiting headers, close the listener briefly, and re-listen
        // on the same port to simulate an interface drop and return.
        req.socket.resetAndDestroy();
        if (!restartPromise) {
          restartPromise = controls.closeListenerOnly().then(
            () =>
              new Promise<void>((resolve) => {
                controls.schedule(200, () => {
                  void startRawTcpHttpServer(
                    (retryReq) => {
                      secondRequests += 1;
                      retryReq.socket.end(rawFinalTextClose("MACOS_SWITCH_OK"));
                    },
                    { port: controls.port },
                  )
                    .catch((err) => {
                      restartError = err;
                    })
                    .finally(() => resolve());
                });
              }),
          );
        }
      });

      const result = await runFx(
        ["ask", "--json", "--no-save", "recover after loopback switch"],
        {
          cwd: fixture.workspace,
          env: baseGatewayEnv(fixture, metadata.baseUrl, first.url, {
            FX_TEST_RECOVERY_RETRY_BUDGET_MS: "10000",
          }),
          timeoutMs: 15_000,
        },
      );
      if (restartPromise) await restartPromise;

      expect(restartError).toBeUndefined();
      expect(result.timedOut).toBe(false);
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(first.requests).toHaveLength(1);
      expect(secondRequests).toBe(1);
      expect(JSON.parse(result.stdout).output).toContain("MACOS_SWITCH_OK");
    },
    TEST_TIMEOUT_MS,
  );

  // #19 Part B: CODEOWNERS lists both gateway transport and request recovery policy.
  test("#19b CODEOWNERS lists /src/gateway/ and /src/core/recovery/", () => {
    const codeownersPath = join(REPO_ROOT, ".github", "CODEOWNERS");
    expect(existsSync(codeownersPath)).toBe(true);
    const content = readFileSync(codeownersPath, "utf8");
    expect(content).toContain("/src/gateway/");
    expect(content).toContain("/src/core/recovery/");
  });
});
