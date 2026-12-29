import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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

const SECRET = "SYNTH_TYPING_FUZZ_SECRET_442910";
const SEEDS = Array.from({ length: 24 }, (_, i) => (0x7832_0001 + i) >>> 0);
const TIMEOUT_MS = 180_000;

type Fault = "bare_402" | "quota_402" | "missing_404" | "rejected_400" | "too_long" | "content_filter";
const FAULTS: Fault[] = ["bare_402", "quota_402", "missing_404", "rejected_400", "too_long", "content_filter"];
const DRAFTS = [
  "keep 12 draft",
  "note 2 check 1",
  "wip 1a2",
  "hello 1 world 2",
  "plan 2 first",
  "edit 1 line 2",
];

function mulberry32(seed: number) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((r) => {
    resolve = r;
  });
  return { promise, resolve };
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

function heldSse(id: string, firstDelta: string, endDelta: string, release: Promise<void>): Response {
  const enc = new TextEncoder();
  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      controller.enqueue(enc.encode(`data: ${JSON.stringify({ type: "text-delta", id, delta: firstDelta })}\n\n`));
      await release;
      controller.enqueue(enc.encode(`data: ${JSON.stringify({ type: "text-delta", id, delta: endDelta })}\n\n`));
      controller.enqueue(enc.encode(`data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\n`));
      controller.enqueue(enc.encode("data: [DONE]\n\n"));
      controller.close();
    },
  });
  return new Response(stream, { status: 200, headers: { "content-type": "text/event-stream" } });
}

function fxEnv(home: string, fxHome: string, gw: { baseUrl: string; chatUrl: string }, proxyUrl: string, tracePath: string, permMode: string) {
  return {
    HOME: home,
    FX_HOME: fxHome,
    AI_GATEWAY_API_KEY: "synthetic-key",
    FX_GATEWAY_BASE_URL: gw.baseUrl,
    FX_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: permMode,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_HERDR: "0",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "host,input",
    HTTP_PROXY: proxyUrl,
    HTTPS_PROXY: proxyUrl,
    NO_PROXY: "127.0.0.1,localhost",
  };
}

describe.skipIf(!tmuxAvailable())("outside fuzz: subagent typing gate and unanswered parent approval (24 fixed seeds)", () => {
  test("24 seeded runs hold wait behind draft as '<name> asks', keep digits in draft, open on Ctrl+X, restore exact draft on Esc", async () => {
    const proxy = await startWatchProxy();
    try {
      for (let group = 0; group < 4; group++) {
        const batch = SEEDS.slice(group * 6, (group + 1) * 6);
        const home = createIsolatedTestHome();
        const fxHome = join(home, ".fx");
        const ws = mkdtempSync(join(tmpdir(), `fx-tgate-fuzz-${group}-`));
        const stderrPath = join(home, "stderr.log");
        const tracePath = join(home, "trace.log");
        mkdirSync(fxHome, { recursive: true });
        writeFileSync(stderrPath, "");
        writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));

        let curSeed = 0;
        let curFault: Fault = "rejected_400";
        let curAgent = "w0";
        let curCallId = "c0";
        let curStreaming = false;
        let curFollowUpSent = false;
        let childGate = deferred();
        let mainGate = deferred();

        const gw = startDynamicFakeGateway((body) => {
          const child = subagentName(body);
          if (child === curAgent) {
            const fault = curFault;
            const seed = curSeed;
            return childGate.promise.then(() => faultResponse(fault, seed));
          }
          if (child !== null) return sseText("cd", "CHILD_OK");
          const hasCallResult = body.includes(`"toolCallId":"${curCallId}"`) || body.includes(`"tool_call_id":"${curCallId}"`);
          if (hasCallResult && !curFollowUpSent) {
            curFollowUpSent = true;
            const hex = curSeed.toString(16);
            if (curStreaming) {
              return heldSse(`ms_${hex}`, `MAIN_STRM_${hex} `, `MAIN_DONE_${hex}`, mainGate.promise);
            }
            return sseText(`md_${hex}`, `MAIN_DONE_${hex}`);
          }
          if (body.includes(`TG_TURN_${curSeed.toString(16)}`) && !hasCallResult) {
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
            width: 110,
            height: 22,
            env: fxEnv(home, fxHome, gw, proxy.url, tracePath, "auto"),
          });
          await session.waitForComposer(20_000);

          for (let i = 0; i < batch.length; i++) {
            curSeed = batch[i]!;
            const hex = curSeed.toString(16);
            const rng = mulberry32(curSeed);
            curFault = FAULTS[Math.floor(rng() * FAULTS.length)]!;
            curAgent = `w${group}${i}`;
            curCallId = `tg_${hex}`;
            curStreaming = rng() > 0.5;
            curFollowUpSent = false;
            childGate = deferred();
            mainGate = deferred();

            const draft = `${DRAFTS[Math.floor(rng() * DRAFTS.length)]!} s${i}`;
            const extra = rng() > 0.5 ? "1" : "2";
            const fullDraft = `${draft}${extra}`;
            const want = expectedTitle(curFault);

            await session.sendText(`TG_TURN_${hex}`);
            await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              return plain.includes(curStreaming ? `MAIN_STRM_${hex}` : `MAIN_DONE_${hex}`);
            }, 20_000);

            await session.sendLiteral(draft);
            await session.waitForPane((p) => stripAnsi(p).includes(draft), 15_000);

            childGate.resolve();
            const heldPane = await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              return plain.includes(`${curAgent} asks`) && plain.includes("ctrl+x");
            }, 25_000);
            const heldPlain = stripAnsi(heldPane);
            expect(heldPlain, `seed=${hex} must hold card while typing`).not.toContain(want);
            expect(heldPlain, `seed=${hex} draft intact while held`).toContain(draft);

            // Typing a digit while held must land in the draft, never answer the card.
            await session.sendLiteral(extra);
            const afterDigit = await session.waitForPane((p) => stripAnsi(p).includes(fullDraft), 15_000);
            const afterDigitPlain = stripAnsi(afterDigit);
            expect(afterDigitPlain).not.toContain(want);
            expect(afterDigitPlain).toContain(`${curAgent} asks`);

            const reveal = group === 0 && i === 0 ? "delete" : group === 0 && i === 1 ? "send" : "ctrl_x";
            if (reveal === "delete") {
              for (let k = 0; k < fullDraft.length; k += 1) await session.sendKeys("BSpace");
            } else if (reveal === "send") {
              await session.sendKeys("Enter");
            } else {
              // One-key reach: Ctrl+X pulls up the held card directly onto main.
              await session.sendKeys("C-x");
            }
            const cardPane = await session.waitForPane((p) => stripAnsi(p).includes(want), 15_000);
            const cardPlain = stripAnsi(cardPane);
            expect(cardPlain).not.toContain(SECRET);
            expect(cardPlain).not.toContain("\x1b");
            expect(cardPlain).not.toMatch(/\d\)\s+Other/);

            // Escape cancels the subagent's wait; Ctrl+X restores the exact draft untouched.
            await session.sendKeys("Escape");
            const restoredPane = await session.waitForPane((p) => {
              const plain = stripAnsi(p);
              return !plain.includes(want) && (reveal !== "ctrl_x" || plain.includes(fullDraft));
            }, 15_000);
            if (reveal === "ctrl_x") expect(stripAnsi(restoredPane)).toContain(fullDraft);

            if (curStreaming) {
              mainGate.resolve();
              await session.waitForPane((p) => stripAnsi(p).includes(`MAIN_DONE_${hex}`), 20_000);
            }

            if (reveal === "ctrl_x") {
              // Clear draft (C-u also disarms EnterGuard) and wait for clean composer.
              await session.sendKeys("C-e");
              await session.sendKeys("C-u");
              await session.waitForPane((p) => !stripAnsi(p).includes(fullDraft), 15_000);
            } else {
              await session.waitForComposer(15_000);
            }
          }

          expect(readFileSync(stderrPath, "utf8")).not.toContain(SECRET);
          expect(readFileSync(tracePath, "utf8")).not.toContain(SECRET);
        } finally {
          childGate.resolve();
          mainGate.resolve();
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

  test("unanswered parentRoutedApproval lends approval prompt to main once main finishes without answering", async () => {
    const proxy = await startWatchProxy();
    const home = createIsolatedTestHome();
    const fxHome = join(home, ".fx");
    const ws = mkdtempSync(join(tmpdir(), "fx-tgate-perm-"));
    const stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    mkdirSync(join(fxHome, "agents", "permw"), { recursive: true });
    writeFileSync(stderrPath, "");
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ sandbox: "none" }));
    writeFileSync(join(fxHome, "agents", "permw", "profile.json"), JSON.stringify({
      description: "Runs one shell command",
      tools: ["shell"],
      permission_mode: "ask",
    }));

    const marker = join(ws, "perm-ran.txt");
    let childCalls = 0;
    let mainIgnored = false;
    const gw = startDynamicFakeGateway((body) => {
      const child = subagentName(body);
      if (child === "permw") {
        childCalls += 1;
        if (childCalls === 1) {
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "perm_shell_1", toolName: "shell", input: { command: `printf ok > ${shellQuote(marker)}` } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return sseText("perm_c_done", "PERM_CHILD_DONE");
      }
      if (!body.includes('"perm_start"')) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "perm_start", toolName: "subagent", input: { request: { action: "message", agent: "permw", message: "RUN_PERM", profile: "permw" } } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (body.includes("I wait for your approval to run") && !mainIgnored) {
        mainIgnored = true;
        return sseText("perm_m_ign", "MAIN_IGNORED_PERM");
      }
      return sseText("perm_m_ok", "MAIN_PERM_OK");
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
        width: 110,
        height: 22,
        env: fxEnv(home, fxHome, gw, proxy.url, tracePath, "auto"),
      });
      await session.waitForComposer(20_000);
      await session.sendText("START_UNANSWERED_PERM");
      await session.waitForPane((p) => stripAnsi(p).includes("MAIN_IGNORED_PERM"), 25_000);
      const pane = await session.waitForPane((p) => {
        const plain = stripAnsi(p);
        return plain.includes("perm-ran.txt") && /Allow once|Run this command|Yes/i.test(plain);
      }, 25_000);
      expect(stripAnsi(pane)).toContain("permw");
      expect(existsSync(marker)).toBe(false);
      await session.sendKeys("1");
      await session.waitForPane(() => existsSync(marker), 20_000);
      expect(readFileSync(marker, "utf8")).toBe("ok");
      expect(proxy.hits).toEqual([]);
    } finally {
      if (session) await session.kill().catch(() => {});
      gw.stop();
      proxy.close();
      rmSync(ws, { recursive: true, force: true });
      cleanupIsolatedTestHome(home);
    }
  }, 90_000);
});
