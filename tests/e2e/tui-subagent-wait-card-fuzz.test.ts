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

const SECRET = "SYNTH_WAIT_FUZZ_SECRET_991827";
const SEEDS = Array.from({ length: 24 }, (_, i) => (0x7816_0001 + i) >>> 0);
const TIMEOUT_MS = 180_000;

type Fault = "bare_402" | "quota_402" | "missing_404" | "rejected_400" | "too_long" | "content_filter";
const FAULTS: Fault[] = ["bare_402", "quota_402", "missing_404", "rejected_400", "too_long", "content_filter"];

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
  return new Promise((resolve, reject) => {
    const hits: string[] = [];
    const srv: Server = createServer((sock) => {
      sock.once("data", (d) => hits.push(d.toString("utf8", 0, 80)));
      sock.destroy();
    });
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const { port } = srv.address() as AddressInfo;
      resolve({ url: `http://127.0.0.1:${port}`, hits, close: () => srv.close() });
    });
  });
}

function partText(content: unknown): string {
  if (typeof content === "string") return content;
  return Array.isArray(content) ? content.map((p: any) => (typeof p === "string" ? p : p?.text ?? "")).join("") : "";
}

function subagentName(body: string): string | null {
  try {
    const parsed = JSON.parse(body);
    const msgs = Array.isArray(parsed?.prompt) ? parsed.prompt : Array.isArray(parsed?.messages) ? parsed.messages : [];
    for (const m of msgs) {
      if (m.role !== "system") continue;
      const hit = /You are the subagent "([^"]+)"/.exec(partText(m.content));
      if (hit) return hit[1]!;
    }
  } catch {}
  return null;
}

function faultResponse(fault: Fault, seed: number): Response {
  const err = (status: number, body: object) =>
    new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
  const tainted = `seed=${seed} Bearer ${SECRET} \x1b[31m`;
  switch (fault) {
    case "bare_402": return err(402, { error: { message: `Payment required ${tainted}` } });
    case "quota_402": return err(402, { error: { message: `Out of credits ${tainted}`, code: "insufficient_quota" } });
    case "missing_404": return err(404, { error: { message: `model_not_found ${tainted}`, code: "model_not_found" } });
    case "rejected_400": return err(400, { error: { message: `Invalid param ${tainted}` } });
    case "too_long": return err(400, { error: { message: `context_length_exceeded ${tainted}`, code: "context_length_exceeded" } });
    case "content_filter": return fakeGatewaySse([{ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } }]);
  }
}

function expectedTitle(fault: Fault): string {
  switch (fault) {
    case "bare_402":
    case "quota_402": return "Out of credits. What should fx do?";
    case "missing_404": return `Model '${FAKE_GATEWAY_MODEL}' not found. What should fx do?`;
    case "rejected_400": return "The provider rejected this request. What should fx do?";
    case "too_long": return "Still too long after compacting. What should fx do?";
    case "content_filter": return "Blocked by the content filter. What should fx do?";
  }
}

function sseText(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

describe.skipIf(!tmuxAvailable())("outside fuzz: unified wait card in question_prompt (24 fixed seeds)", () => {
  test("24 seeded random fault orders across real fx render exact card, omit Other, cancel cleanly, and leak no secret", async () => {
    const proxy = await startWatchProxy();
    try {
      for (let group = 0; group < 4; group++) {
        const batch = SEEDS.slice(group * 6, (group + 1) * 6);
        const home = createIsolatedTestHome();
        const fxHome = join(home, ".fx");
        const ws = mkdtempSync(join(tmpdir(), `fx-wait-fuzz-${group}-`));
        const stderrPath = join(home, "stderr.log");
        const tracePath = join(home, "trace.log");
        mkdirSync(fxHome, { recursive: true });
        writeFileSync(stderrPath, "");
        writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));

        let curSeed = 0;
        let curFault: Fault = "rejected_400";
        let curAgent = "w0";
        let curCallId = "c0";
        let checkedOpenScreen = false;
        const gw = startDynamicFakeGateway((body) => {
          const child = subagentName(body);
          if (child === curAgent) return faultResponse(curFault, curSeed);
          if (child !== null) return sseText("cd", "CHILD_OK");
          if (body.includes("MAIN_OOC_CHECK")) return faultResponse("quota_402", 99);
          if (body.includes(`"toolCallId":"${curCallId}"`) || body.includes(`"tool_call_id":"${curCallId}"`)) {
            return sseText(`md_${curSeed}`, `MAIN_DONE_${curSeed.toString(16)}`);
          }
          if (body.includes(`FUZZ_TURN_${curSeed.toString(16)}`)) {
            return fakeGatewaySse([
              { type: "tool-call", toolCallId: curCallId, toolName: "subagent", input: { request: { action: "message", agent: curAgent, message: `TASK_${curSeed}` } } },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          return sseText("oth", "OK");
        }, {
          classifierDecision: "clear",
          models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
        });

        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: ws,
            stderrPath,
            width: 100,
            height: 20,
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
              FX_TRACE_SCOPES: "host,input",
              HTTP_PROXY: proxy.url,
              HTTPS_PROXY: proxy.url,
              NO_PROXY: "127.0.0.1,localhost",
            },
          });
          await session.waitForComposer(20_000);

          for (let i = 0; i < batch.length; i++) {
            curSeed = batch[i]!;
            const rng = mulberry32(curSeed);
            curFault = FAULTS[Math.floor(rng() * FAULTS.length)]!;
            curAgent = `w${group}${i}`;
            curCallId = `call_${curSeed.toString(16)}`;
            const want = expectedTitle(curFault);

            await session.sendText(`FUZZ_TURN_${curSeed.toString(16)}`);
            const pane = await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              if (!plain.includes(want) || !plain.includes(`${curAgent} asks`)) return false;
              if (curFault === "bare_402" || curFault === "quota_402") {
                return plain.includes("I added credits, retry");
              }
              return true;
            }, 25_000);
            const plain = stripAnsi(pane);
            expect(plain).not.toContain(SECRET);
            expect(plain).not.toContain("\x1b");
            expect(plain).not.toMatch(/\d\)\s+Other/);
            if (curFault === "bare_402" || curFault === "quota_402") {
              expect(plain).toContain(`4) Open ${curAgent}'s screen`);
              expect(plain).toContain("1–4 choose now");
              if (!checkedOpenScreen) {
                checkedOpenScreen = true;
                await session.sendKeys("4");
                const onWorker = await session.waitForPane((p) => stripAnsi(p).includes("1–3 choose now") && !stripAnsi(p).includes(`${curAgent} asks`) && !stripAnsi(p).includes("'s screen"), 15_000);
                expect(stripAnsi(onWorker)).toContain("I added credits, retry");
                await session.sendKeys("Escape");
                await session.waitForPane((p) => stripAnsi(p).includes(`${curAgent} · failed`), 15_000);
                await session.sendKeys("C-x");
                await session.waitForText("enter switch", 10_000);
                for (let k = 0; k <= i; k += 1) await session.sendKeys("Up");
                await session.sendKeys("Enter");
                await session.waitForPane((p) => stripAnsi(p).includes("main ↓"), 10_000);
                await session.waitForComposer(15_000);
                continue;
              }
            }
            if (rng() > 0.5) await session.sendKeys("Down");
            await session.sendKeys("Escape");
            await session.waitForPane((p) => !stripAnsi(p).includes(want), 15_000);
            await session.waitForComposer(15_000);
          }
          if (group === 0) {
            await session.sendText("MAIN_OOC_CHECK");
            const own = stripAnsi(await session.waitForPane((p) => stripAnsi(p).includes("Switch provider") && stripAnsi(p).includes("I added credits, retry"), 25_000));
            expect(own).not.toContain("'s screen");
            expect(own).not.toMatch(/\d\)\s+Other/);
            await session.sendKeys("Escape");
            await session.waitForComposer(15_000);
          }
          expect(readFileSync(stderrPath, "utf8")).not.toContain(SECRET);
          expect(readFileSync(tracePath, "utf8")).not.toContain(SECRET);
        } finally {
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
  }, TIMEOUT_MS);
});
