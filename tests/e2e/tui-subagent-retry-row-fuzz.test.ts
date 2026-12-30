import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { type AddressInfo, createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  shellQuote,
  startDynamicFakeGateway,
  tmuxAvailable,
  TmuxSession,
} from "./tmux-helpers";

const stripAnsi = (s: string) => s.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "");

process.env.FX_E2E_DISABLE_DOTENV = "1";

const SECRET = "SYNTH_RETRY_ROW_SECRET_441920";
const SEEDS = Array.from({ length: 24 }, (_, i) => (0x7839_0001 + i) >>> 0);
const TIMEOUT_MS = 180_000;

type RetryKind = "server_503" | "rate_429";

function mulberry32(seed: number) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function startWatchProxy(): Promise<{ url: string; hits: string[]; close: () => void }> {
  const hits: string[] = [];
  const server: Server = createServer((socket) => {
    let seen = "";
    socket.on("data", (chunk) => {
      seen += chunk.toString("latin1");
      if (seen.includes("\r\n")) {
        hits.push(seen.split("\r\n")[0] ?? "unknown");
        socket.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n");
      }
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address() as AddressInfo;
      resolve({ url: `http://127.0.0.1:${port}`, hits, close: () => server.close() });
    });
  });
}

function sseText(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function retryResponse(kind: RetryKind, seed: number): Response {
  const status = kind === "server_503" ? 503 : 429;
  const msg = `${kind} seed=${seed} Bearer ${SECRET} \x1b[31m`;
  return new Response(JSON.stringify({ error: { message: msg } }), {
    status,
    headers: { "content-type": "application/json", "retry-after": "60" },
  });
}

function expectedCause(kind: RetryKind): string {
  return kind === "server_503" ? "Gateway error" : "Rate limited";
}

function subagentName(body: string): string | null {
  const m = /You are the subagent \\"([a-z0-9_-]+)\\"/.exec(body);
  return m ? m[1]! : null;
}

describe("outside fuzz: live-row subagent retrying text (24 fixed seeds, Option A brackets)", () => {
  test.skipIf(!tmuxAvailable())(
    "24 seeded runs surface retrying count and cause in the idle live row without popping a card or leaking secrets",
    async () => {
      const proxy = await startWatchProxy();
      try {
        for (let group = 0; group < 4; group += 1) {
          const batch = SEEDS.slice(group * 6, group * 6 + 6);
          const home = createIsolatedTestHome();
          const fxHome = join(home, ".fx");
          mkdirSync(fxHome, { recursive: true });
          const ws = mkdtempSync(join(tmpdir(), `fx-retry-fuzz-${group}-`));
          const stderrPath = join(home, "stderr.log");
          const tracePath = join(home, "trace.log");
          writeFileSync(stderrPath, "");

          let curSeed = 0;
          let curKind: RetryKind = "server_503";
          let curTwo = false;
          let curRetryAgent = "";
          let curSlowAgent = "";
          let curCallId1 = "";
          let curCallId2 = "";
          let slowRelease: (() => void) | null = null;
          let slowPromise = Promise.resolve();

          const gw = startDynamicFakeGateway(async (body) => {
            const child = subagentName(body);
            if (child === curRetryAgent) return retryResponse(curKind, curSeed);
            if (child === curSlowAgent) {
              await slowPromise;
              return sseText("sd", "SLOW_DONE");
            }
            if (child !== null) return sseText("cd", "CHILD_OK");
            const hex = curSeed.toString(16);
            if (body.includes(`RF_TURN_${hex}`) && !body.includes(`"${curCallId1}"`)) {
              const events: Array<Record<string, unknown>> = [
                { type: "tool-call", toolCallId: curCallId1, toolName: "subagent", input: { request: { action: "message", agent: curRetryAgent, message: `FAIL_${hex}` } } },
              ];
              if (curTwo) {
                events.push({ type: "tool-call", toolCallId: curCallId2, toolName: "subagent", input: { request: { action: "message", agent: curSlowAgent, message: `SLOW_${hex}` } } });
              }
              events.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
              return fakeGatewaySse(events as never);
            }
            return sseText(`md_${hex}`, `MAIN_IDLE_${hex}`);
          }, {
            classifierDecision: "clear",
            models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
          });

          const isNarrow = group === 3;
          let session: TmuxSession | null = null;
          try {
            session = await TmuxSession.create({
              cmd: shellQuote(FX_BIN),
              cwd: ws,
              stderrPath,
              width: isNarrow ? 50 : 100,
              height: 18,
              env: {
                HOME: home,
                FX_HOME: fxHome,
                AI_GATEWAY_API_KEY: "synthetic-key",
                FX_GATEWAY_BASE_URL: gw.baseUrl,
                FX_GATEWAY_CHAT_URL: gw.chatUrl,
                FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
                FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
                FX_MODEL: FAKE_GATEWAY_MODEL,
                FX_PERMISSION_MODE: "auto",
                FX_SOUND: "0",
                FX_AUTO_UPGRADE: "0",
                FX_DISABLE_KEYCHAIN: "1",
                FX_E2E_DISABLE_DOTENV: "1",
                FX_HERDR: "0",
                FX_TRACE_LOG: tracePath,
                FX_TRACE_SCOPES: "host",
                HTTP_PROXY: proxy.url,
                HTTPS_PROXY: proxy.url,
                NO_PROXY: "127.0.0.1,localhost",
              },
            });
            await session.waitForComposer(20_000);

            for (let i = 0; i < batch.length; i += 1) {
              curSeed = batch[i]!;
              const hex = curSeed.toString(16);
              const rng = mulberry32(curSeed);
              curKind = rng() > 0.5 ? "server_503" : "rate_429";
              curTwo = rng() > 0.5;
              curRetryAgent = `r${group}${i}`;
              curSlowAgent = curTwo ? `s${group}${i}` : "";
              curCallId1 = `c1_${hex}`;
              curCallId2 = `c2_${hex}`;
              slowPromise = new Promise<void>((r) => { slowRelease = r; });

              const expectedCount = curTwo ? 2 : 1;
              const waitingPrefix = `Waiting on ${expectedCount} subagent${expectedCount === 1 ? "" : "s"}`;
              const cause = expectedCause(curKind);

              await session.sendText(`RF_TURN_${hex}`);
              const pane = await session.waitForPane((p) => {
                const plain = stripAnsi(p);
                return plain.includes(waitingPrefix) && plain.includes("1 retrying");
              }, 25_000);
              const plain = stripAnsi(pane);
              expect(plain).toContain(waitingPrefix);
              expect(plain).toContain("1 retrying");
              if (!isNarrow) {
                expect(plain).toContain(`${waitingPrefix} (1 retrying · ${cause})`);
              } else {
                expect(plain).toContain(`${waitingPrefix} (1 retrying`);
                const waitLines = plain.split("\n").filter((l) => l.includes("Waiting on"));
                expect(waitLines).toHaveLength(1);
                expect(waitLines[0]!).toContain("…");
              }
              expect(plain).toContain("main ↓");
              expect(plain).not.toMatch(/\d+ subagents? working/);
              expect(plain).not.toContain("What should fx do?");
              expect(plain).not.toContain(SECRET);
              expect(plain).not.toContain("\x1b");

              slowRelease?.();
              await session.sendKeys("Down");
              await session.waitForText("enter switch", 10_000);
              await session.sendLiteral(curRetryAgent);
              await session.sendKeys("Enter");
              await session.waitForPane((p) => stripAnsi(p).includes(`FAIL_${hex}`), 15_000);
              await session.sendKeys("Escape");
              await session.waitForPane((p) => stripAnsi(p).includes(`${curRetryAgent} ·`) && stripAnsi(p).includes("↓"), 15_000);
              await session.sendKeys("Down");
              await session.waitForText("enter switch", 10_000);
              await session.sendLiteral("main");
              await session.sendKeys("Enter");
              await session.waitForPane((p) => stripAnsi(p).includes("main ↓") || stripAnsi(p).includes("main ·"), 15_000);
              await session.waitForPane((p) => !stripAnsi(p).includes("Waiting on"), 15_000);
            }
            expect(readFileSync(stderrPath, "utf8")).not.toContain(SECRET);
            expect(readFileSync(tracePath, "utf8")).not.toContain(SECRET);
          } finally {
            slowRelease?.();
            if (session) await session.kill().catch(() => {});
            gw.stop();
            rmSync(ws, { recursive: true, force: true });
            cleanupIsolatedTestHome(home);
          }
        }
        expect(proxy.hits).toEqual([]);
      } finally {
        proxy.close();
      }
    },
    TIMEOUT_MS,
  );
});
