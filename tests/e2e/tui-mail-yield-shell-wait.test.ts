import { describe, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, fxChildEnv } from "../evals/eval-helpers";
import {
  cleanupFixture, createFixture, fxEnv, gwToolResults, isSubagentReq, parseTrace,
  readPid, readStderr, releaseGates, sseCalls, TIMEOUT, traceTail, type Fixture, type Gateway,
} from "./deferred-shell-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { spawnFx } from "./fx-spawn";
import { processAlive } from "./process-alive";
import { FAKE_GATEWAY_MODEL, TmuxSession, fakeGatewayFinalText, heldFakeGatewayFinalText, shellQuote, startDynamicFakeGateway, tmuxAvailable } from "./tmux-helpers";
import { contentText, parseToolResultJson } from "./tool-result-json";

// Never read process.env.FX_BIN: fx sets FX_BIN for every child command it runs.
const BIN = process.env.FX_TEST_BIN ?? FX_BIN;
const tTui = test.skipIf(!tmuxAvailable());
const TRACE_SCOPES = "agent,tool,worker,shell,managed-execution,interrupt,permission,session,subagent,input,mailbox,monitor";
const GW_OPTS = { classifierDecision: "clear" as const, models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] };
const YIELD_WAIT_MS = 5_000;

type ToolCallSpec = { id: string; name: string; input: Record<string, unknown> };
type ParentReq = { raw: string; at: number };

function heldSse(initialEvents: object[] = []) {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  let closed = false;
  let timer: ReturnType<typeof setInterval> | undefined;
  let response: Response | undefined;
  let pending: object[] | undefined;

  const stopTimer = () => { if (timer) clearInterval(timer); timer = undefined; };
  const close = () => {
    if (closed) return;
    closed = true;
    stopTimer();
    try { controller?.close(); } catch {}
  };
  const enqueue = (target: ReadableStreamDefaultController<Uint8Array>, text: string) => {
    if (closed) return;
    try { target.enqueue(encoder.encode(text)); } catch { closed = true; stopTimer(); }
  };
  const release = (events: object[]) => {
    if (closed) return;
    if (!controller) { pending = events; return; }
    stopTimer();
    enqueue(controller, `${events.map((e) => `data: ${JSON.stringify(e)}\n\n`).join("")}data: [DONE]\n\n`);
    close();
  };
  const releaseCalls = (calls: readonly ToolCallSpec[], text?: string) => {
    const ev: object[] = text ? [{ type: "text-delta", id: "t1", delta: text }] : [];
    for (const c of calls) ev.push({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input });
    ev.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 12 }, outputTokens: { total: 10 } } });
    release(ev);
  };
  const releaseText = (text: string) => release([
    { type: "text-delta", id: "t1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 6 }, outputTokens: { total: 6 } } },
  ]);
  const create = () => new Response(new ReadableStream<Uint8Array>({
    start(c) {
      controller = c;
      if (closed) { c.close(); return; }
      for (const e of initialEvents) enqueue(c, `data: ${JSON.stringify(e)}\n\n`);
      const ping = () => enqueue(c, ": hold-response\n\n");
      ping();
      if (!closed) timer = setInterval(ping, 50);
      if (pending !== undefined) release(pending);
    },
    cancel() { closed = true; stopTimer(); },
  }), { headers: { "content-type": "text/event-stream" } });

  return { get response() { response ??= create(); return response; }, release, releaseCalls, releaseText, dispose: close };
}

function subagentName(raw: string): string | null {
  try {
    for (const m of JSON.parse(raw).prompt ?? []) {
      if (m?.role !== "system" && m?.role !== "user") continue;
      const match = /You are the subagent "([^"]+)"/.exec(contentText(m.content));
      if (match) return match[1]!;
    }
  } catch {}
  return null;
}

const isTitleReq = (raw: string) => raw.includes("Generate a short title");

function makeFixture(tag: string, settings: Record<string, unknown> = { session_titles: false }): Fixture {
  const f = createFixture(`my-${tag}`);
  writeFileSync(join(f.home, ".fx", "settings.json"), `${JSON.stringify(settings)}\n`);
  return f;
}

function isolatedEnv(f: Fixture, gw: Gateway, overrides: Record<string, string | undefined> = {}) {
  return fxEnv(f, gw, {
    FX_HOME: join(f.home, ".fx"),
    FX_PERMISSION_MODE: "full-access",
    FX_TRACE_SCOPES: TRACE_SCOPES,
    ...overrides,
  });
}

async function launchTui(f: Fixture, gw: Gateway, env: Record<string, string | undefined> = {}): Promise<TmuxSession> {
  const s = await TmuxSession.create({
    cmd: shellQuote(BIN),
    cwd: f.workspace,
    width: 120,
    height: 40,
    isolated: true,
    remainOnExit: true,
    stderrPath: f.stderrPath,
    env: isolatedEnv(f, gw, env),
  });
  await s.waitForComposer(TIMEOUT);
  return s;
}

function sleepCmd(f: Fixture, name: string, seconds: number, extra = ""): string {
  const pidPath = join(f.markers, `${name}.pid`);
  f.pids.push(pidPath);
  return `printf %s $$ > .m/${name}.pid; ${extra}: > .m/${name}.ready; exec sleep ${seconds}`;
}

function shellRun(id: string, command: string, yieldMs = 60_000): ToolCallSpec {
  return { id, name: "shell", input: { action: "run", command, yield_time_ms: yieldMs } };
}

function shellStop(id: string, sessionId: string): ToolCallSpec {
  return { id, name: "shell", input: { action: "stop", session_id: sessionId, force: true } };
}

function mailPostedTimestamps(tracePath: string): number[] {
  return parseTrace(tracePath)
    .filter((e) => e.scope === "worker" && e.event === "mail_posted")
    .map((e) => Number(e.raw.slice(0, e.raw.indexOf(" "))));
}

function mailPostedCount(tracePath: string): number {
  return mailPostedTimestamps(tracePath).length;
}

function expectYieldedRunning(rawBody: string, callId: string, label: string): string {
  const res = gwToolResults(rawBody).find((r) => r.toolCallId === callId);
  expect(res, `${label}: missing tool result ${callId}`).toBeDefined();
  const parsed = parseToolResultJson(res!.rawOutput);
  expect(parsed.state, `${label}: expected state=running, got ${JSON.stringify(parsed)}`).toBe("running");
  expect(typeof parsed.session_id, `${label}: missing session_id`).toBe("string");
  expect((parsed.session_id as string).length, `${label}: empty session_id`).toBeGreaterThan(0);
  expect(typeof parsed.steering_notice, `${label}: missing steering_notice in ${JSON.stringify(parsed)}`).toBe("string");
  return parsed.session_id as string;
}

describe("mail yields active shell wait with burst batching", () => {
  tTui("1: TUI lone shell(run) yields promptly on subagent report while command stays alive", async () => {
    const f = makeFixture("subagent-report");
    const parentReqs: ParentReq[] = [];
    const w1Hold = heldFakeGatewayFinalText();
    let w1Started = false;
    let sessionId = "";
    let aliveAtYield = false;
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      if (isSubagentReq(raw)) { w1Started = true; return w1Hold.response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "Report when ready." } }]);
      if (n === 2) return sseCalls([shellRun("sh_1", sleepCmd(f, "sh", 60, "echo ALIVE; : > .m/sh.alive; "))]);
      if (n === 3) {
        const pid = readPid(join(f.markers, "sh.pid"));
        aliveAtYield = pid !== null && processAlive(pid);
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_1");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
        return sessionId ? sseCalls([shellStop("stop_1", sessionId)]) : fakeGatewayFinalText("NO_SID");
      }
      return fakeGatewayFinalText("CASE1_DONE");
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "300" });
      await s.sendText("Start worker and sleep.");
      await waitForPath(join(f.markers, "sh.alive"), TIMEOUT);
      await waitForPath(join(f.markers, "sh.ready"), TIMEOUT);
      expect(await waitForCondition(() => w1Started, TIMEOUT), "w1 never started").toBe(true);
      const pid = readPid(join(f.markers, "sh.pid"))!;
      expect(pid).not.toBeNull();
      await Bun.sleep(350);

      const beforeMail = mailPostedCount(f.tracePath);
      const releasedAt = Date.now();
      w1Hold.release("REPORT_TOKEN_1");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail, TIMEOUT), `w1 report never delivered\n${traceTail(f.tracePath)}`).toBe(true);

      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `shell(run) did not yield within ${YIELD_WAIT_MS}ms after subagent report (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      expect(parentReqs[2]!.at - releasedAt).toBeLessThan(YIELD_WAIT_MS);
      expect(aliveAtYield, `underlying shell PID ${pid} died before stop`).toBe(true);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_1", "case1");
      expect(parentReqs[2]!.raw).toContain("REPORT_TOKEN_1");
      await s.waitForReplyAndTurnEnd("CASE1_DONE", TIMEOUT);
      expect(readStderr(f)).toBe("");
    } finally { w1Hold.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("[dev-experiment:monitor] 2: TUI lone shell(run) yields promptly on monitor until match", async () => {
    const f = makeFixture("monitor-until", { session_titles: false, experimental: { monitor: true } });
    const parentReqs: ParentReq[] = [];
    const monGate = join(f.markers, "mon.go");
    f.pids.push(join(f.markers, "mon.pid"));
    f.releases.push(monGate);
    const monCmd = `printf %s $$ > .m/mon.pid; : > .m/mon.ready; while [ ! -f .m/mon.go ]; do sleep 0.05; done; echo MATCH_TOKEN_1; sleep 60`;
    let sessionId = "";
    let aliveAtYield = false;
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "mon_1", name: "monitor", input: { action: "start", command: monCmd, label: "watch-match", until: "MATCH_TOKEN_1" } }]);
      if (n === 2) return sseCalls([shellRun("sh_2", sleepCmd(f, "sh", 60))]);
      if (n === 3) {
        const pid = readPid(join(f.markers, "sh.pid"));
        aliveAtYield = pid !== null && processAlive(pid);
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_2");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
        return sessionId ? sseCalls([shellStop("stop_2", sessionId)]) : fakeGatewayFinalText("NO_SID");
      }
      return fakeGatewayFinalText("CASE2_DONE");
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "300" });
      await s.sendText("Start monitor and sleep.");
      await waitForPath(join(f.markers, "mon.ready"), TIMEOUT);
      await waitForPath(join(f.markers, "sh.ready"), TIMEOUT);
      const pid = readPid(join(f.markers, "sh.pid"))!;
      expect(pid).not.toBeNull();
      await Bun.sleep(350);

      const beforeMail = mailPostedCount(f.tracePath);
      const triggeredAt = Date.now();
      writeFileSync(monGate, "go\n");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail, TIMEOUT), `monitor event never posted\n${traceTail(f.tracePath)}`).toBe(true);

      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `shell(run) did not yield within ${YIELD_WAIT_MS}ms after monitor until match (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      expect(parentReqs[2]!.at - triggeredAt).toBeLessThan(YIELD_WAIT_MS);
      expect(aliveAtYield, `underlying shell PID ${pid} died before stop`).toBe(true);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_2", "case2");
      expect(parentReqs[2]!.raw).toContain("MATCH_TOKEN_1");
      await s.waitForReplyAndTurnEnd("CASE2_DONE", TIMEOUT);
      expect(readStderr(f)).toBe("");
    } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("3: TUI report arriving during model generation yields subsequent shell(run) after grace", async () => {
    const f = makeFixture("during-gen");
    const parentReqs: ParentReq[] = [];
    const w1Hold = heldFakeGatewayFinalText();
    const parent2Hold = heldSse([{ type: "text-delta", id: "t0", delta: "Planning..." }]);
    let w1Started = false;
    let sessionId = "";
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      if (isSubagentReq(raw)) { w1Started = true; return w1Hold.response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "Report while I think." } }]);
      if (n === 2) return parent2Hold.response;
      if (n === 3) {
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_3");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
        return sessionId ? sseCalls([shellStop("stop_3", sessionId)]) : fakeGatewayFinalText("NO_SID");
      }
      return fakeGatewayFinalText("CASE3_DONE");
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "300" });
      await s.sendText("Think while worker runs.");
      expect(await waitForCondition(() => w1Started && parentReqs.length === 2, TIMEOUT), "waiting for w1 and held parent req #2").toBe(true);

      const beforeMail = mailPostedCount(f.tracePath);
      w1Hold.release("GEN_REPORT_TOKEN");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail, TIMEOUT), `w1 report never posted during generation\n${traceTail(f.tracePath)}`).toBe(true);
      expect(parentReqs.length, "child report must not interrupt open model generation").toBe(2);

      const finishAt = Date.now();
      parent2Hold.releaseCalls([shellRun("sh_3", sleepCmd(f, "sh", 60))]);
      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `shell(run) started after queued report did not yield within ${YIELD_WAIT_MS}ms (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      expect(parentReqs[2]!.at - finishAt).toBeLessThan(YIELD_WAIT_MS);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_3", "case3");
      expect(parentReqs[2]!.raw).toContain("GEN_REPORT_TOKEN");
      await s.waitForReplyAndTurnEnd("CASE3_DONE", TIMEOUT);
      expect(readStderr(f)).toBe("");
    } finally { w1Hold.dispose(); parent2Hold.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("4: TUI Esc Esc stops shell(run) that yielded for subagent report", async () => {
    const f = makeFixture("esc-stop");
    const parentReqs: ParentReq[] = [];
    const w1Hold = heldFakeGatewayFinalText();
    const parent3Hold = heldFakeGatewayFinalText();
    let w1Started = false;
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      if (isSubagentReq(raw)) { w1Started = true; return w1Hold.response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "Trigger yield." } }]);
      if (n === 2) return sseCalls([shellRun("sh_4", sleepCmd(f, "sh", 60))]);
      return parent3Hold.response;
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "300" });
      await s.sendText("Start worker and sleep for cancel.");
      await waitForPath(join(f.markers, "sh.ready"), TIMEOUT);
      expect(await waitForCondition(() => w1Started, TIMEOUT), "w1 never started").toBe(true);
      const pid = readPid(join(f.markers, "sh.pid"))!;
      expect(pid).not.toBeNull();
      expect(processAlive(pid)).toBe(true);
      await Bun.sleep(350);

      const beforeMail = mailPostedCount(f.tracePath);
      w1Hold.release("ESC_REPORT_TOKEN");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail, TIMEOUT), `w1 report never posted\n${traceTail(f.tracePath)}`).toBe(true);

      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `shell(run) did not yield within ${YIELD_WAIT_MS}ms before Esc Esc (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_4", "case4");
      expect(parentReqs[2]!.raw).toContain("ESC_REPORT_TOKEN");
      expect(processAlive(pid), `PID ${pid} should stay alive after yield before Esc Esc`).toBe(true);

      await s.sendInterruptEscapePair(TIMEOUT);
      await s.waitForPane((p) => p.includes("Cancelled"), TIMEOUT);
      expect(await waitForCondition(() => !processAlive(pid), 5_000), `PID ${pid} survived Esc Esc`).toBe(true);
      expect(readStderr(f)).toBe("");
    } finally { w1Hold.dispose(); parent3Hold.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("5a: TUI user message past started grace is not delayed by .child 2s batch window", async () => {
    const f = makeFixture("user-urgent");
    const parentReqs: ParentReq[] = [];
    const w1Hold = heldFakeGatewayFinalText();
    let w1Started = false;
    let sessionId = "";
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      if (isSubagentReq(raw)) { w1Started = true; return w1Hold.response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "Batch check." } }]);
      if (n === 2) return sseCalls([shellRun("sh_5a", sleepCmd(f, "sh", 60))]);
      if (n === 3) {
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_5a");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
        return sessionId ? sseCalls([shellStop("stop_5a", sessionId)]) : fakeGatewayFinalText("NO_SID");
      }
      return fakeGatewayFinalText("CASE5A_DONE");
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "2000" });
      await s.sendText("Start worker and sleep.");
      await waitForPath(join(f.markers, "sh.ready"), TIMEOUT);
      expect(await waitForCondition(() => w1Started, TIMEOUT), "w1 never started").toBe(true);
      await Bun.sleep(2_150);

      const beforeMail = mailPostedCount(f.tracePath);
      w1Hold.release("CHILD_BATCH_TOKEN_5A");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail, TIMEOUT), `w1 report never posted\n${traceTail(f.tracePath)}`).toBe(true);
      const postedAt = Date.now();
      await Bun.sleep(100);

      const submitAt = Date.now();
      await s.sendText("USER_URGENT_TOKEN");
      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `user message did not yield shell(run) (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      const wakeAt = parentReqs[2]!.at;
      expect(wakeAt - submitAt, `user message delayed: ${wakeAt - submitAt}ms after submit, ${wakeAt - postedAt}ms after child mail`).toBeLessThan(1_200);
      expect(wakeAt - postedAt, `user message waited for .child batch window (${wakeAt - postedAt}ms)`).toBeLessThan(1_600);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_5a", "case5a");
      expect(parentReqs[2]!.raw).toContain("USER_URGENT_TOKEN");
      expect(parentReqs[2]!.raw).toContain("CHILD_BATCH_TOKEN_5A");
      await s.waitForReplyAndTurnEnd("CASE5A_DONE", TIMEOUT);
      expect(readStderr(f)).toBe("");
    } finally { w1Hold.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("5b: TUI .child report alone past started grace waits the 2s batch window and batches second report", async () => {
    const f = makeFixture("child-batch-wait");
    const parentReqs: ParentReq[] = [];
    const holds = { w1: heldFakeGatewayFinalText(), w2: heldFakeGatewayFinalText() };
    const started = new Set<string>();
    let sessionId = "";
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      const name = subagentName(raw);
      if (name === "w1" || name === "w2") { started.add(name); return holds[name].response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([
        { id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "First." } },
        { id: "spawn_w2", name: "subagent", input: { action: "message", agent: "w2", message: "Second." } },
      ]);
      if (n === 2) return sseCalls([shellRun("sh_5b", sleepCmd(f, "sh", 60))]);
      if (n === 3) {
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_5b");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
        return sessionId ? sseCalls([shellStop("stop_5b", sessionId)]) : fakeGatewayFinalText("NO_SID");
      }
      return fakeGatewayFinalText("CASE5B_DONE");
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "2000" });
      await s.sendText("Start two workers and sleep.");
      await waitForPath(join(f.markers, "sh.ready"), TIMEOUT);
      expect(await waitForCondition(() => started.size === 2, TIMEOUT), `only ${started.size}/2 workers started`).toBe(true);
      await Bun.sleep(2_150);

      const beforeMail = mailPostedCount(f.tracePath);
      holds.w1.release("BATCH_TOKEN_FIRST");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) >= beforeMail + 1, TIMEOUT), `w1 never posted\n${traceTail(f.tracePath)}`).toBe(true);
      const firstPostedAt = Date.now();
      await Bun.sleep(600);
      holds.w2.release("BATCH_TOKEN_SECOND");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) >= beforeMail + 2, TIMEOUT), `w2 never posted\n${traceTail(f.tracePath)}`).toBe(true);

      const yielded = await waitForCondition(() => parentReqs.length >= 3, 6_000);
      expect(yielded, `shell(run) did not yield within 6000ms after .child batch (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      const elapsed = parentReqs[2]!.at - firstPostedAt;
      expect(elapsed, `.child report yielded too early (${elapsed}ms < 1800ms batch window)`).toBeGreaterThanOrEqual(1_800);
      expect(elapsed, `.child report waited too long (${elapsed}ms)`).toBeLessThan(6_000);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_5b", "case5b");
      expect(parentReqs[2]!.raw).toContain("BATCH_TOKEN_FIRST");
      expect(parentReqs[2]!.raw).toContain("BATCH_TOKEN_SECOND");
      await s.waitForReplyAndTurnEnd("CASE5B_DONE", TIMEOUT);
      expect(readStderr(f)).toBe("");
    } finally { holds.w1.dispose(); holds.w2.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("6: TUI 10 subagents x 5 reports (50 burst) wake parent once in default 1s batch window", async () => {
    const f = makeFixture("burst-50");
    const agents = Array.from({ length: 10 }, (_, i) => `s${i + 1}`);
    const expectedTokens = agents.flatMap((a) => Array.from({ length: 5 }, (_, r) => `BURST_${a}_R${r + 1}`));
    const holds = new Map(agents.map((a) => [a, heldSse()]));
    const subStarted = new Set<string>();
    const subTurns = new Map<string, number>();
    const parentReqs: ParentReq[] = [];
    const tokensPerWakeup: number[] = [];
    let sessionId = "";
    let extraWakeups = 0;
    let interactSeq = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      const name = subagentName(raw);
      if (name && holds.has(name)) {
        const turn = (subTurns.get(name) ?? 0) + 1;
        subTurns.set(name, turn);
        if (turn === 1) { subStarted.add(name); return holds.get(name)!.response; }
        return fakeGatewayFinalText(`BURST_${name}_R5`);
      }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls(agents.map((a) => ({ id: `spawn_${a}`, name: "subagent", input: { action: "message", agent: a, message: `BURST_TASK ${a}` } })));
      if (n === 2) return sseCalls([shellRun("sh_burst", sleepCmd(f, "long", 120), 120_000)]);
      const results = gwToolResults(raw);
      if (!sessionId) {
        const r = results.find((x) => x.toolCallId === "sh_burst");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
      }
      if (results.some((x) => x.toolCallId === "stop_burst")) return fakeGatewayFinalText("BURST_DONE");
      extraWakeups += 1;
      const seen = expectedTokens.filter((t) => raw.includes(t)).length;
      tokensPerWakeup.push(seen);
      if (seen === expectedTokens.length) return sessionId ? sseCalls([shellStop("stop_burst", sessionId)]) : fakeGatewayFinalText("BURST_DONE");
      interactSeq += 1;
      return sseCalls([{ id: `int_${interactSeq}`, name: "shell", input: { action: "interact", session_id: sessionId, yield_time_ms: 120_000 } }]);
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      // Omit FX_TEST_STEER_YIELD_GRACE_MS to exercise the production default 1_000 ms window.
      // Keep trace scopes focused so 10 concurrent subagents are not slowed by session-chunk logs.
      s = await launchTui(f, gw, { FX_TRACE_SCOPES: "worker,shell,subagent,managed-execution" });
      await s.sendText("Spawn 10 workers and run long command.");
      await waitForPath(join(f.markers, "long.ready"), TIMEOUT);
      expect(await waitForCondition(() => subStarted.size === 10, TIMEOUT), `only ${subStarted.size}/10 subagents started`).toBe(true);
      await Bun.sleep(1_150);

      const baseMail = mailPostedCount(f.tracePath);
      for (const a of agents) {
        holds.get(a)!.releaseCalls(Array.from({ length: 4 }, (_, i) => ({
          id: `${a}_m${i + 1}`, name: "subagent", input: { action: "message", agent: "parent", message: `BURST_${a}_R${i + 1}` },
        })));
      }
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) - baseMail >= 50, 10_000), `expected 50 mail_posted, got ${mailPostedCount(f.tracePath) - baseMail}\n${traceTail(f.tracePath)}`).toBe(true);
      const postedTs = mailPostedTimestamps(f.tracePath).slice(baseMail, baseMail + 50);
      const burstSpanMs = postedTs.at(-1)! - postedTs[0]!;

      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `shell(run) did not yield within ${YIELD_WAIT_MS}ms after 50-report burst (burstSpanMs=${burstSpanMs}, parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      await s.waitForReplyAndTurnEnd("BURST_DONE", TIMEOUT);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_burst", "case6");
      expect(extraWakeups, `expected 1 wake-up for all 50 reports (burstSpanMs=${burstSpanMs}, tokensPerWakeup=${JSON.stringify(tokensPerWakeup)})`).toBe(1);
      expect(tokensPerWakeup).toEqual([50]);
      expect(readStderr(f)).toBe("");
    } finally { for (const h of holds.values()) h.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, 45_000);

  test("7: fx ask (saved session) lone shell(run) yields promptly on subagent report", async () => {
    const f = makeFixture("ask-saved");
    const parentReqs: ParentReq[] = [];
    const w1Hold = heldFakeGatewayFinalText();
    let w1Started = false;
    let sessionId = "";
    let aliveAtYield = false;
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      if (isSubagentReq(raw)) { w1Started = true; return w1Hold.response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "Report to ask." } }]);
      if (n === 2) return sseCalls([shellRun("sh_7", sleepCmd(f, "asksh", 60))]);
      if (n === 3) {
        const pid = readPid(join(f.markers, "asksh.pid"));
        aliveAtYield = pid !== null && processAlive(pid);
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_7");
        if (r) { const p = parseToolResultJson(r.rawOutput); if (typeof p.session_id === "string") sessionId = p.session_id; }
        return sessionId ? sseCalls([shellStop("stop_7", sessionId)]) : fakeGatewayFinalText("NO_SID");
      }
      return fakeGatewayFinalText("CASE7_DONE");
    }, GW_OPTS);

    const env = fxChildEnv({ NO_COLOR: "1", ...isolatedEnv(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "300" }) });
    const proc = spawnFx(["ask", "--json", "--full-access", "Start worker and sleep."], { cwd: f.workspace, env, bin: BIN, stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    const status: { exited: boolean; code: number | null } = { exited: false, code: null };
    proc.stdout!.on("data", (c: Buffer) => { stdout += c.toString(); });
    proc.stderr!.on("data", (c: Buffer) => { stderr += c.toString(); });
    const done = new Promise<void>((res) => proc.on("close", (code) => { status.exited = true; status.code = code; res(); }));

    try {
      await waitForPath(join(f.markers, "asksh.ready"), TIMEOUT);
      expect(await waitForCondition(() => w1Started || status.exited, TIMEOUT), `w1 never started (exited=${status.exited} code=${status.code} stderr=${stderr})`).toBe(true);
      expect(status.exited, `fx ask exited early (code=${status.code} stderr=${stderr})`).toBe(false);
      await Bun.sleep(350);

      const beforeMail = mailPostedCount(f.tracePath);
      const releasedAt = Date.now();
      w1Hold.release("ASK_REPORT_TOKEN");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail || status.exited, TIMEOUT), `w1 report never posted (stderr=${stderr})\n${traceTail(f.tracePath)}`).toBe(true);

      const yielded = await waitForCondition(() => parentReqs.length >= 3 || status.exited, YIELD_WAIT_MS);
      expect(yielded && parentReqs.length >= 3, `fx ask shell(run) did not yield within ${YIELD_WAIT_MS}ms after subagent report (parentReqs=${parentReqs.length}, exited=${status.exited}, stderr=${stderr})\n${traceTail(f.tracePath)}`).toBe(true);
      expect(parentReqs[2]!.at - releasedAt).toBeLessThan(YIELD_WAIT_MS);
      expect(await waitForCondition(() => status.exited, TIMEOUT), `fx ask did not exit (stderr=${stderr})`).toBe(true);
      expect(status.code, stderr).toBe(0);
      const json = JSON.parse(stdout);
      expect(typeof json.session_id).toBe("string");
      expect(json.session_id.length).toBeGreaterThan(0);
      expectYieldedRunning(parentReqs[2]!.raw, "sh_7", "case7");
      expect(aliveAtYield, "fx ask underlying shell PID died before stop").toBe(true);
      expect(parentReqs[2]!.raw).toContain("ASK_REPORT_TOKEN");
    } finally {
      w1Hold.dispose();
      if (!status.exited) { try { proc.kill("SIGKILL"); } catch {} }
      await done;
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  tTui("8: TUI TTY shell(run, tty=true) yields on subagent report, stays alive, and is not a cancelled failure", async () => {
    const f = makeFixture("tty-report");
    const parentReqs: ParentReq[] = [];
    const w1Hold = heldFakeGatewayFinalText();
    let w1Started = false;
    let sessionId = "";
    let aliveAtYield = false;
    const gw = startDynamicFakeGateway((raw) => {
      if (isTitleReq(raw)) return fakeGatewayFinalText("title");
      if (isSubagentReq(raw)) { w1Started = true; return w1Hold.response; }
      parentReqs.push({ raw, at: Date.now() });
      const n = parentReqs.length;
      if (n === 1) return sseCalls([{ id: "spawn_w1", name: "subagent", input: { action: "message", agent: "w1", message: "Report while TTY runs." } }]);
      if (n === 2) return sseCalls([{
        id: "sh_8",
        name: "shell",
        input: { action: "run", tty: true, command: sleepCmd(f, "tty", 60, "echo TTY_ALIVE; : > .m/tty.alive; "), yield_time_ms: 60_000 },
      }]);
      if (n === 3) {
        const pid = readPid(join(f.markers, "tty.pid"));
        aliveAtYield = pid !== null && processAlive(pid);
        const r = gwToolResults(raw).find((x) => x.toolCallId === "sh_8");
        if (r) {
          try {
            const p = parseToolResultJson(r.rawOutput);
            if (typeof p.session_id === "string") sessionId = p.session_id;
          } catch {}
        }
        return sessionId ? sseCalls([shellStop("stop_8", sessionId)]) : fakeGatewayFinalText("CASE8_NO_SID");
      }
      return fakeGatewayFinalText("CASE8_DONE");
    }, GW_OPTS);

    let s: TmuxSession | undefined;
    try {
      s = await launchTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "300", FX_TRACE_SCOPES: `${TRACE_SCOPES},terminal` });
      await s.sendText("Start worker and TTY sleep.");
      await waitForPath(join(f.markers, "tty.alive"), TIMEOUT);
      await waitForPath(join(f.markers, "tty.ready"), TIMEOUT);
      expect(await waitForCondition(() => w1Started, TIMEOUT), "w1 never started").toBe(true);
      const pid = readPid(join(f.markers, "tty.pid"))!;
      expect(pid).not.toBeNull();
      await Bun.sleep(350);

      const beforeMail = mailPostedCount(f.tracePath);
      const releasedAt = Date.now();
      w1Hold.release("TTY_REPORT_TOKEN_1");
      expect(await waitForCondition(() => mailPostedCount(f.tracePath) > beforeMail, TIMEOUT), `w1 report never delivered\n${traceTail(f.tracePath)}`).toBe(true);

      const yielded = await waitForCondition(() => parentReqs.length >= 3, YIELD_WAIT_MS);
      expect(yielded, `TTY shell(run) did not yield within ${YIELD_WAIT_MS}ms after subagent report (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);
      expect(parentReqs[2]!.at - releasedAt).toBeLessThan(YIELD_WAIT_MS);

      const res = gwToolResults(parentReqs[2]!.raw).find((r) => r.toolCallId === "sh_8");
      expect(res, "case8: missing sh_8 tool result").toBeDefined();
      expect(res!.outputType, `case8: TTY yield returned error/denied: ${res!.outputText}\n${traceTail(f.tracePath)}`).not.toMatch(/^error|execution-denied/);
      expect(res!.outputText.toLowerCase(), `case8: TTY yield returned cancelled failure: ${res!.outputText}`).not.toContain("cancelled");
      expectYieldedRunning(parentReqs[2]!.raw, "sh_8", "case8");
      expect(aliveAtYield, `underlying TTY PID ${pid} died before stop`).toBe(true);
      expect(parentReqs[2]!.raw).toContain("TTY_REPORT_TOKEN_1");
      await s.waitForReplyAndTurnEnd("CASE8_DONE", TIMEOUT);
      expect(readStderr(f)).toBe("");
    } finally { w1Hold.dispose(); releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("9: fixed-seed outside fuzz across 20 random report/shell orders", async () => {
    const SEED = 0x1a2b3c4d;
    const COUNT = 20;
    const CONCURRENCY = 3; // At most 3 concurrent fx processes.
    const phases = ["during_gen", "during_run", "during_interact"] as const;
    const extras = ["none", "user_steer", "esc_cancel"] as const;
    type FuzzSpec = {
      index: number;
      reportCount: number;
      staggered: boolean;
      phase: (typeof phases)[number];
      extra: (typeof extras)[number];
    };
    const mulberry32 = (seed: number) => {
      let a = seed >>> 0;
      return () => {
        a = (a + 0x6d2b79f5) >>> 0;
        let t = Math.imul(a ^ (a >>> 15), 1 | a);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
    };
    const rng = mulberry32(SEED);
    const specs: FuzzSpec[] = Array.from({ length: COUNT }, (_, index) => ({
      index,
      reportCount: 1 + Math.floor(rng() * 4),
      staggered: rng() < 0.5,
      phase: phases[Math.floor(rng() * phases.length)]!,
      extra: extras[Math.floor(rng() * extras.length)]!,
    }));

    const runOne = async (spec: FuzzSpec) => {
      const label = `fuzz#${spec.index}(${spec.phase},${spec.extra},n=${spec.reportCount},${spec.staggered ? "stag" : "burst"})`;
      const graceMs = spec.extra === "user_steer" ? 250 : 100;
      const f = makeFixture(`fz-${spec.index}`);
      const agents = Array.from({ length: spec.reportCount }, (_, k) => `w${k + 1}`);
      const tokens = agents.map((a) => `FZ${spec.index}_${a.toUpperCase()}`);
      const userToken = `FZ${spec.index}_USER`;
      const doneSentinel = `FZ${spec.index}_DONE`;
      const holds = new Map(agents.map((a) => [a, heldFakeGatewayFinalText()]));
      const started = new Set<string>();
      const parentReqs: ParentReq[] = [];
      const seenTokens = new Set<string>();
      const checkedWaits = new Set<string>();
      const yieldChecks: Array<{ callId: string; outputType: string; outputText: string; parsed: Record<string, unknown>; aliveAtYield: boolean }> = [];
      const nonYieldNotices: Array<{ callId: string; hasNotice: boolean }> = [];
      const parent2Hold = heldSse([{ type: "text-delta", id: "t0", delta: "Planning..." }]);
      let parentCancelHold: ReturnType<typeof heldFakeGatewayFinalText> | undefined;
      let sessionId = "";
      let lastWaitId = "wait_0";
      let interactSeq = 0;
      let sawUserToken = false;
      let sawStop = false;

      const gw = startDynamicFakeGateway((raw) => {
        if (isTitleReq(raw)) return fakeGatewayFinalText("title");
        const name = subagentName(raw);
        if (name && holds.has(name)) { started.add(name); return holds.get(name)!.response; }
        parentReqs.push({ raw, at: Date.now() });
        const n = parentReqs.length;
        if (n === 1) {
          const calls: ToolCallSpec[] = agents.map((a) => ({
            id: `sp_${a}`,
            name: "subagent",
            input: { action: "message", agent: a, message: `FZ ${spec.index} ${a}` },
          }));
          if (spec.phase === "during_interact") calls.push(shellRun("bg_0", sleepCmd(f, "sh", 60), 0));
          return sseCalls(calls);
        }
        const results = gwToolResults(raw);
        if (n === 2) {
          if (spec.phase === "during_interact") {
            const bg = results.find((r) => r.toolCallId === "bg_0");
            if (bg) {
              const p = parseToolResultJson(bg.rawOutput) as Record<string, unknown>;
              if (typeof p.session_id === "string") sessionId = p.session_id;
              nonYieldNotices.push({ callId: "bg_0", hasNotice: p.steering_notice !== undefined });
            }
            return sseCalls([{ id: "wait_0", name: "shell", input: { action: "interact", session_id: sessionId, yield_time_ms: 60_000 } }]);
          }
          if (spec.phase === "during_run") return sseCalls([shellRun("wait_0", sleepCmd(f, "sh", 60), 60_000)]);
          return parent2Hold.response;
        }
        const stopRes = results.find((r) => r.toolCallId === "stop_0");
        if (stopRes) {
          if (!sawStop) {
            sawStop = true;
            try {
              const p = parseToolResultJson(stopRes.rawOutput) as Record<string, unknown>;
              nonYieldNotices.push({ callId: "stop_0", hasNotice: p.steering_notice !== undefined });
            } catch {}
          }
          return fakeGatewayFinalText(doneSentinel);
        }
        const waitRes = results.find((r) => r.toolCallId === lastWaitId);
        if (waitRes && !checkedWaits.has(lastWaitId)) {
          checkedWaits.add(lastWaitId);
          const pid = readPid(join(f.markers, "sh.pid"));
          const parsed = parseToolResultJson(waitRes.rawOutput) as Record<string, unknown>;
          if (!sessionId && typeof parsed.session_id === "string") sessionId = parsed.session_id;
          yieldChecks.push({
            callId: lastWaitId,
            outputType: waitRes.outputType,
            outputText: waitRes.outputText,
            parsed,
            aliveAtYield: pid !== null && processAlive(pid),
          });
        }
        for (const tk of tokens) if (raw.includes(tk)) seenTokens.add(tk);
        if (raw.includes(userToken)) sawUserToken = true;
        if (spec.extra === "esc_cancel" && yieldChecks.length >= 1) {
          parentCancelHold ??= heldFakeGatewayFinalText();
          return parentCancelHold.response;
        }
        const allReportsSeen = seenTokens.size === tokens.length;
        const userDone = spec.extra !== "user_steer" || sawUserToken;
        if ((allReportsSeen && userDone) || interactSeq >= 10) {
          return sessionId ? sseCalls([shellStop("stop_0", sessionId)]) : fakeGatewayFinalText(doneSentinel);
        }
        interactSeq += 1;
        lastWaitId = `int_${interactSeq}`;
        return sseCalls([{ id: lastWaitId, name: "shell", input: { action: "interact", session_id: sessionId, yield_time_ms: 60_000 } }]);
      }, GW_OPTS);

      const waitStartedInTrace = () =>
        parseTrace(f.tracePath).some((e) => e.scope === "tool" && e.event === "execution_start" && e.fields.call_id === "wait_0");

      let s: TmuxSession | undefined;
      try {
        s = await launchTui(f, gw, {
          FX_TEST_STEER_YIELD_GRACE_MS: String(graceMs),
          FX_TRACE_SCOPES: "worker,tool,shell,subagent,managed-execution",
        });
        await s.sendText(`Run ${label}`);
        expect(await waitForCondition(() => started.size === spec.reportCount, TIMEOUT), `${label}: only ${started.size}/${spec.reportCount} workers started`).toBe(true);
        const baseMail = mailPostedCount(f.tracePath);
        let posted = 0;
        const releaseAgent = async (idx: number) => {
          holds.get(agents[idx]!)!.release(tokens[idx]!);
          posted += 1;
          expect(await waitForCondition(() => mailPostedCount(f.tracePath) >= baseMail + posted, TIMEOUT), `${label}: ${agents[idx]} never posted\n${traceTail(f.tracePath)}`).toBe(true);
        };

        if (spec.phase === "during_gen") {
          expect(await waitForCondition(() => parentReqs.length === 2, TIMEOUT), `${label}: missing held parent req #2`).toBe(true);
          const genCount = spec.staggered ? 1 : spec.reportCount;
          for (let k = 0; k < genCount; k += 1) await releaseAgent(k);
          expect(parentReqs.length, `${label}: child report interrupted open SSE`).toBe(2);
          parent2Hold.releaseCalls([shellRun("wait_0", sleepCmd(f, "sh", 60), 60_000)]);
          expect(await waitForCondition(() => readPid(join(f.markers, "sh.pid")) !== null || yieldChecks.length >= 1, TIMEOUT), `${label}: shell never started after gen`).toBe(true);
          if (spec.extra === "user_steer") await s.sendText(userToken);
          for (let k = genCount; k < spec.reportCount; k += 1) {
            if (spec.extra === "esc_cancel" && yieldChecks.length >= 1) break;
            await Bun.sleep(graceMs + 120);
            if (spec.extra === "esc_cancel" && yieldChecks.length >= 1) break;
            await releaseAgent(k);
          }
        } else {
          await waitForPath(join(f.markers, "sh.ready"), TIMEOUT);
          if (spec.phase === "during_interact") {
            expect(await waitForCondition(waitStartedInTrace, TIMEOUT), `${label}: wait_0 interact never started\n${traceTail(f.tracePath)}`).toBe(true);
          }
          await Bun.sleep(graceMs + 60);
          await releaseAgent(0);
          if (spec.extra === "user_steer") {
            await Bun.sleep(40);
            await s.sendText(userToken);
          }
          for (let k = 1; k < spec.reportCount; k += 1) {
            if (spec.staggered) {
              if (spec.extra === "esc_cancel" && yieldChecks.length >= 1) break;
              await Bun.sleep(graceMs + 120);
              if (spec.extra === "esc_cancel" && yieldChecks.length >= 1) break;
            }
            await releaseAgent(k);
          }
        }

        const pid = readPid(join(f.markers, "sh.pid"));
        expect(pid, `${label}: missing shell PID`).not.toBeNull();
        expect(await waitForCondition(() => yieldChecks.length >= 1, YIELD_WAIT_MS), `${label}: wait did not yield within ${YIELD_WAIT_MS}ms (parentReqs=${parentReqs.length})\n${traceTail(f.tracePath)}`).toBe(true);

        if (spec.extra === "esc_cancel") {
          expect(yieldChecks[0]!.aliveAtYield, `${label}: PID ${pid} died before Esc Esc`).toBe(true);
          expect(seenTokens.size, `${label}: no report token delivered before cancel`).toBeGreaterThanOrEqual(1);
          expect(parentReqs[2]!.raw, `${label}: missing first report token`).toContain(tokens[0]!);
          await s.sendInterruptEscapePair(TIMEOUT);
          await s.waitForPane((p) => p.includes("Cancelled"), TIMEOUT);
          if (spec.phase === "during_interact") {
            // `interact` yields pass started_here=false, so an older background command stays alive on Esc Esc.
            expect(processAlive(pid!), `${label}: older background PID ${pid} should survive Esc Esc`).toBe(true);
          } else {
            expect(await waitForCondition(() => !processAlive(pid!), 5_000), `${label}: PID ${pid} survived Esc Esc`).toBe(true);
          }
        } else {
          await s.waitForReplyAndTurnEnd(doneSentinel, TIMEOUT);
          expect(seenTokens.size, `${label}: missing report tokens (saw ${[...seenTokens].join(",")}, expected ${tokens.join(",")})\n${traceTail(f.tracePath)}`).toBe(tokens.length);
          if (spec.extra === "user_steer") expect(sawUserToken, `${label}: missing user steer token`).toBe(true);
          expect(await waitForCondition(() => !processAlive(pid!), 5_000), `${label}: PID ${pid} survived shell(stop)`).toBe(true);
        }

        for (const yc of yieldChecks) {
          expect(yc.outputType, `${label}: ${yc.callId} returned error: ${yc.outputText}`).not.toMatch(/^error|execution-denied/);
          expect(yc.parsed.state, `${label}: ${yc.callId} expected running`).toBe("running");
          expect(typeof yc.parsed.steering_notice, `${label}: ${yc.callId} missing steering_notice`).toBe("string");
          expect(yc.aliveAtYield, `${label}: ${yc.callId} PID died on yield`).toBe(true);
        }
        for (const ny of nonYieldNotices) {
          expect(ny.hasNotice, `${label}: non-yielded ${ny.callId} unexpectedly carried steering_notice`).toBe(false);
        }
        expect(readStderr(f), `${label}: non-empty stderr`).toBe("");
      } finally {
        for (const h of holds.values()) h.dispose();
        parent2Hold.dispose();
        parentCancelHold?.dispose();
        releaseGates(f);
        gw.stop();
        if (s) await s.kill();
        cleanupFixture(f);
      }
    };

    let next = 0;
    const workers = Array.from({ length: CONCURRENCY }, async () => {
      while (next < specs.length) {
        const idx = next;
        next += 1;
        await runOne(specs[idx]!);
      }
    });
    await Promise.all(workers);
  }, 120_000);
});
