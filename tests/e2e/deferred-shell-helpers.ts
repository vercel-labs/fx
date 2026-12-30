import { expect } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv, runFx } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { bunSpawnFxSync, spawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import { processAlive } from "./process-alive";
import { endedLogLines, onlySessionId, rootSessionIds, savedSession, savedToolCallIds, savedToolResults } from "./saved-sessions";
import { FAKE_GATEWAY_MODEL, TmuxSession, fakeGatewayFinalText, fakeGatewaySse, heldFakeGatewayFinalText, shellQuote, startDynamicFakeGateway, type startFakeGateway } from "./tmux-helpers";
import { contentText, stripCarriedContextNotes } from "./tool-result-json";

export const TIMEOUT = 30_000;
const TRACE_SCOPES = "agent,tool,worker,shell,managed-execution,interrupt,permission,session,subagent,input,mailbox";
const TRACE_RE = /^(\d+) \[([^\]]+)\] (?:event=(\S+)(?: (.*))?|(.*))$/;
const KV_RE = /\b([A-Za-z_][A-Za-z0-9_]*)=([^\s]+)/g;

export type Gateway = ReturnType<typeof startFakeGateway> | ReturnType<typeof startDynamicFakeGateway>;
export type TraceEvent = { raw: string; scope: string; event: string | null; message: string; fields: Record<string, string> };
export type GwResult = { toolCallId: string; toolName: string; outputText: string; outputType: string; rawOutput: unknown };
export type CallExpect = { id: string; toolName: string; outputIncludes?: string; expectSuccess?: boolean };
export type Fixture = { root: string; home: string; workspace: string; markers: string; tracePath: string; stderrPath: string; pids: string[]; releases: string[] };

export function createFixture(tag: string): Fixture {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-ds-${tag}-`)));
  const home = createIsolatedTestHome();
  const workspace = join(root, "workspace");
  const markers = join(workspace, ".m");
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
  mkdirSync(markers, { recursive: true });
  return { root, home, workspace, markers, tracePath: join(home, "fx-trace.log"), stderrPath: join(root, "stderr.log"), pids: [], releases: [] };
}

export function releaseGates(f: Fixture): void {
  for (const r of f.releases) if (!existsSync(r)) try { writeFileSync(r, "go\n"); } catch {}
}

export function cleanupFixture(f: Fixture): void {
  releaseGates(f);
  for (const pf of f.pids) {
    const pid = readPid(pf);
    if (pid !== null && processAlive(pid)) try { process.kill(pid, "SIGKILL"); } catch {}
  }
  rmSync(f.root, { recursive: true, force: true });
  cleanupIsolatedTestHome(f.home);
}

const track = (f: Fixture, name: string): string => { const p = join(f.markers, `${name}.pid`); f.pids.push(p); return p; };
export const readPid = (p: string): number | null => { if (!existsSync(p)) return null; const n = Number.parseInt(readFileSync(p, "utf8").trim(), 10); return Number.isSafeInteger(n) && n > 1 ? n : null; };
export const readCount = (f: Fixture, name: string): number => { const p = join(f.markers, `${name}.count`); return existsSync(p) ? readFileSync(p, "utf8").split("\n").filter(Boolean).length : 0; };
export const readStderr = (f: Fixture): string => (existsSync(f.stderrPath) ? readFileSync(f.stderrPath, "utf8") : "");
export const mtimeMs = (f: Fixture, file: string): number => statSync(join(f.markers, file)).mtimeMs;

export function barrierCmd(f: Fixture, name: string, peers: readonly string[], tok: string, steps = 100): string {
  track(f, name);
  const checks = peers.map((p) => `[ -f .m/${p}.ready ]`).join(" && ");
  return `printf %s $$ > .m/${name}.pid; echo x >> .m/${name}.count; : > .m/${name}.ready; i=0; while [ $i -lt ${steps} ]; do if ${checks}; then : > .m/${name}.barrier_ok; break; fi; sleep 0.02; i=$((i+1)); done; echo ${tok}; : > .m/${name}.end`;
}

export function gatedCmd(f: Fixture, name: string, rel: string, tok: string, steps = 400): string {
  track(f, name);
  f.releases.push(join(f.markers, rel));
  return `printf %s $$ > .m/${name}.pid; echo x >> .m/${name}.count; : > .m/${name}.ready; i=0; while [ $i -lt ${steps} ] && [ ! -f .m/${rel} ]; do sleep 0.02; i=$((i+1)); done; echo ${tok}; : > .m/${name}.end`;
}

export function fastCmd(f: Fixture, name: string, tok: string): string {
  track(f, name);
  return `printf %s $$ > .m/${name}.pid; echo x >> .m/${name}.count; echo ${tok}; : > .m/${name}.end`;
}

export function fxEnv(f: Fixture, gw: Gateway, overrides: Record<string, string | undefined> = {}): Record<string, string | undefined> {
  return {
    HOME: f.home, AI_GATEWAY_API_KEY: "fake-deferred-shell-key", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0", FX_NO_OPEN_BROWSER: "1", FX_MODEL: FAKE_GATEWAY_MODEL, FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: gw.baseUrl, FX_GATEWAY_CHAT_URL: gw.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`, FX_TEST_GATEWAY_CREDITS_URL: `${gw.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_UPGRADE_BASE_URL: `${gw.baseUrl}/upgrade`, FX_TRACE_LOG: f.tracePath, FX_TRACE_SCOPES: TRACE_SCOPES, ...overrides,
  };
}

export async function startTui(f: Fixture, gw: Gateway, env: Record<string, string | undefined> = {}): Promise<TmuxSession> {
  const s = await TmuxSession.create({ cmd: shellQuote(FX_BIN), cwd: f.workspace, width: 120, height: 40, isolated: true, remainOnExit: true, stderrPath: f.stderrPath, env: fxEnv(f, gw, env) });
  await s.waitForComposer(TIMEOUT);
  return s;
}

export const runAsk = (args: string[], f: Fixture, gw: Gateway, env: Record<string, string | undefined> = {}) =>
  runFx(["ask", ...args], { cwd: f.workspace, env: fxEnv(f, gw, env), timeoutMs: TIMEOUT });

export function sseCalls(calls: ReadonlyArray<{ id: string; name: string; input: Record<string, unknown> }>, text?: string): Response {
  const ev: object[] = text ? [{ type: "text-delta", id: "t1", delta: text }] : [];
  for (const c of calls) ev.push({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input });
  ev.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 12 }, outputTokens: { total: 10 } } });
  return fakeGatewaySse(ev);
}

export function gwToolResults(rawBody: string): GwResult[] {
  const out: GwResult[] = [];
  for (const m of JSON.parse(rawBody).prompt ?? []) {
    if (m?.role !== "tool" || !Array.isArray(m.content)) continue;
    for (const p of m.content) {
      if (p?.type !== "tool-result") continue;
      const t = p.output && typeof p.output === "object" && typeof p.output.type === "string" ? p.output.type : typeof p.output;
      out.push({ toolCallId: String(p.toolCallId ?? ""), toolName: String(p.toolName ?? ""), outputText: stripCarriedContextNotes(contentText(p.output)), outputType: t, rawOutput: p.output });
    }
  }
  return out;
}

export function isSubagentReq(rawBody: string): boolean {
  try {
    return (JSON.parse(rawBody).prompt ?? []).some((m: any) => (m?.role === "system" || m?.role === "user") && contentText(m.content).includes('You are the subagent "'));
  } catch { return rawBody.includes("You are the subagent"); }
}

export function parseTrace(path: string): TraceEvent[] {
  if (!existsSync(path)) return [];
  const out: TraceEvent[] = [];
  for (const raw of readFileSync(path, "utf8").split("\n")) {
    const m = TRACE_RE.exec(raw);
    if (!m) continue;
    const message = (m[3] !== undefined ? m[4] : m[5]) ?? "";
    const fields: Record<string, string> = {};
    for (const kv of message.matchAll(KV_RE)) fields[kv[1]!] = kv[2]!;
    out.push({ raw, scope: m[2]!, event: m[3] ?? null, message, fields });
  }
  return out;
}

export const traceTail = (path: string, n = 25): string => `trace=${path}:\n${parseTrace(path).slice(-n).map((e) => e.raw).join("\n")}`;

export async function verifyBindings(opts: { home: string; sessionId?: string; requestBody: string; expected: readonly CallExpect[]; label: string }) {
  const { home, requestBody, expected, label } = opts;
  const gw = gwToolResults(requestBody);
  expect(gw.length, `${label}: gw dup/count`).toBe(expected.length);
  expect(new Set(gw.map((r) => r.toolCallId)).size, `${label}: gw dup`).toBe(expected.length);
  const gwMap = new Map(gw.map((r) => [r.toolCallId, r]));
  const assistantIds = (JSON.parse(requestBody).prompt ?? [])
    .filter((m: any) => m?.role === "assistant" && Array.isArray(m.content))
    .flatMap((m: any) => m.content.filter((p: any) => p?.type === "tool-call").map((p: any) => p.toolCallId));

  const sid = opts.sessionId ?? rootSessionIds(home)[0] ?? onlySessionId(home);
  expect(endedLogLines(home, sid).length, `${label}: empty v2 log`).toBeGreaterThan(0);
  const session = await savedSession(home, sid);
  const sCallIds = savedToolCallIds(session.history);
  const sRes = savedToolResults(session.history);
  expect(sRes.length, `${label}: saved count`).toBe(expected.length);
  const sMap = new Map(sRes.map((r) => [String(r.tool_call_id ?? ""), r]));

  for (const e of expected) {
    const g = gwMap.get(e.id);
    expect(g, `${label}: gw missing ${e.id}`).toBeDefined();
    expect(g!.toolName, `${label}: gw name ${e.id}`).toBe(e.toolName);
    expect(g!.outputText, `${label}: gw not executed ${e.id}`).not.toMatch(/not executed/i);
    if (e.expectSuccess) expect(g!.outputType, `${label}: gw err ${e.id}: ${g!.outputText}`).not.toMatch(/^error|execution-denied/);
    if (e.outputIncludes) expect(g!.outputText, `${label}: gw missing ${e.outputIncludes}`).toContain(e.outputIncludes);
    expect(assistantIds, `${label}: gw call ${e.id}`).toContain(e.id);
    expect(sCallIds, `${label}: saved call ${e.id}`).toContain(e.id);
    const sr = sMap.get(e.id);
    expect(sr, `${label}: saved missing ${e.id}`).toBeDefined();
    if (sr.tool_name) expect(sr.tool_name, `${label}: saved name ${e.id}`).toBe(e.toolName);
    if (e.expectSuccess && typeof sr.status === "string") expect(sr.status, `${label}: saved err ${e.id}`).not.toBe("failure");
    const so = typeof sr.output === "string" ? sr.output : contentText(sr.output);
    expect(so, `${label}: saved not executed ${e.id}`).not.toMatch(/not executed/i);
    if (e.outputIncludes) expect(so, `${label}: saved missing ${e.outputIncludes}`).toContain(e.outputIncludes);
  }
  return { session, gwMap, gwIds: gw.map((r) => r.toolCallId), savedIds: sRes.map((r) => String(r.tool_call_id ?? "")) };
}

export function verifyTraceOverlap(tracePath: string, allIds: readonly string[], started: readonly string[], beforeRes: readonly string[], label: string) {
  const events = parseTrace(tracePath);
  const diag = traceTail(tracePath);
  expect(events.length, `${label}: empty trace`).toBeGreaterThan(0);
  expect(events.some((e) => e.raw.includes("invalid_context")), `${label}: invalid_context\n${diag}`).toBe(false);
  const idx = (ev: string, id: string) => events.findIndex((e) => e.event === ev && e.fields.call_id === id);
  for (const id of allIds) expect(idx("execution_result", id), `${label}: missing result ${id}\n${diag}`).toBeGreaterThanOrEqual(0);
  const maxStart = Math.max(...started.map((id) => idx("execution_start", id)));
  const minRes = Math.min(...beforeRes.map((id) => idx("execution_result", id)));
  expect(Math.min(...started.map((id) => idx("execution_start", id))), `${label}: missing start\n${diag}`).toBeGreaterThanOrEqual(0);
  expect(maxStart, `${label}: expected overlap maxStart=${maxStart} < minRes=${minRes}\n${diag}`).toBeLessThan(minRes);
  return { events, idx };
}

export async function saveScreen(name: string, s: TmuxSession): Promise<void> {
  const dir = process.env.FX_SAVE_SCREEN_DIR;
  if (!dir) return;
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, `${name}.txt`), await s.capturePane());
}

export type SubagentCancelOptions = { tag: string; surface: "ask" | "acp"; cancelAction: "stop" | "close"; childYieldMs: number; sibling: "none" | "parent" | "peer" };

const isNamedSubagent = (raw: string, name: string): boolean => {
  try { return (JSON.parse(raw).prompt ?? []).some((m: any) => (m?.role === "system" || m?.role === "user") && contentText(m.content).includes(`You are the subagent "${name}"`)); }
  catch { return false; }
};

export async function runSubagentCancelScenario(opts: SubagentCancelOptions): Promise<void> {
  const f = createFixture(opts.tag);
  writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');
  const livePids: number[] = [];
  const held = { worker: heldFakeGatewayFinalText(), peer: heldFakeGatewayFinalText() };
  let workerPid: number | null = null, siblingPid: number | null = null;
  let workerReady = false, peerReady = false, verified = false, askDone = false, aborted = false, acpClosed = false;
  let fail: unknown, acpProc: ReturnType<typeof spawnFx> | null = null, acpExited: Promise<void> = Promise.resolve(), acpStderr = "";

  const pidCmd = (name: string) => { const p = track(f, name); return `echo $$ > ${shellQuote(`${p}.tmp`)} && mv ${shellQuote(`${p}.tmp`)} ${shellQuote(p)}; exec sleep 60`; };
  const shellCalls = (prefix: string, name: string, yieldMs: number) => sseCalls([
    { id: `${prefix}_1`, name: "shell", input: { request: { action: "run", yield_time_ms: yieldMs, command: pidCmd(name) } } },
    ...(yieldMs > 0 ? [{ id: `${prefix}_2`, name: "shell", input: { request: { action: "run", yield_time_ms: 5000, command: "printf ok" } } }] : []),
  ]);
  const waitPid = async (name: string): Promise<number> => {
    const p = join(f.markers, `${name}.pid`);
    let pid: number | null = null;
    expect(await waitForCondition(() => (pid = readPid(p)) !== null || aborted, 5_000), `${opts.tag}: missing ${name}.pid`).toBe(true);
    expect(pid, `${opts.tag}: aborted waiting for ${name}.pid`).not.toBeNull();
    livePids.push(pid!);
    expect(processAlive(pid!), `${opts.tag}: ${name} pid ${pid} not alive`).toBe(true);
    return pid!;
  };
  const readTrace = () => (existsSync(f.tracePath) ? readFileSync(f.tracePath, "utf8") : "");
  const verify = async (hostAlive: () => boolean) => {
    const want = opts.childYieldMs > 0 ? 1 : 0;
    const diag = () => `${opts.tag} opts=${JSON.stringify(opts)} workerPid=${workerPid} workerAlive=${workerPid !== null && processAlive(workerPid)} siblingPid=${siblingPid} siblingAlive=${siblingPid !== null && processAlive(siblingPid)} ${traceTail(f.tracePath, 40)}`;
    const settled = await waitForCondition(() => /steering-detached command stops done turn_id=\d+ count=\d+/.test(readTrace()) && (want === 0 || (workerPid !== null && !processAlive(workerPid))), 5_000);
    expect(settled, `detached stop did not settle: ${diag()}`).toBe(true);
    expect(hostAlive(), `host exited during check: ${diag()}`).toBe(true);
    expect(workerPid !== null && processAlive(workerPid), `unexpected worker alive state: ${diag()}`).toBe(want === 0);
    if (siblingPid !== null) expect(processAlive(siblingPid), `sibling died: ${diag()}`).toBe(true);
    const text = readTrace();
    const done = [...text.matchAll(/steering-detached command stops done turn_id=(\d+) count=(\d+)/g)];
    expect(done.length, `expected 1 done line: ${diag()}`).toBe(1);
    const [, tid, count] = done[0]!;
    expect(Number(count), `unexpected stop count: ${diag()}`).toBe(want);
    expect([...text.matchAll(new RegExp(`stopping steering-detached command session_id=\\S+ turn_id=${tid} reason=turn_cancelled`, "g"))].length, `unexpected stopping count: ${diag()}`).toBe(want);
    expect(text, `unexpected dropped stop: ${diag()}`).not.toContain("dropped=background_command_stop");
  };
  const handleChild = async (byId: Map<string, GwResult>, name: "worker" | "peer", prefix: string, yieldMs: number) => {
    if (!byId.has(`${prefix}_1`)) return shellCalls(prefix, name, yieldMs);
    try {
      expect(byId.get(`${prefix}_1`)!.outputText, `${opts.tag}: ${name} shell not running`).toContain('"running"');
      const pid = await waitPid(name);
      if (name === "worker") workerPid = pid; else siblingPid = pid;
    } catch (err) { fail ??= err; }
    if (name === "worker") workerReady = true; else peerReady = true;
    return held[name].response;
  };

  const gw = startDynamicFakeGateway(async (raw) => {
    if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
    const byId = new Map(gwToolResults(raw).map((r) => [r.toolCallId, r]));
    if (isNamedSubagent(raw, "worker")) return handleChild(byId, "worker", "w", opts.childYieldMs);
    if (isNamedSubagent(raw, "peer")) return handleChild(byId, "peer", "pr", 200);
    try {
      if (opts.sibling === "parent" && !byId.has("p_1")) return shellCalls("p", "parent", 0);
      if (opts.sibling === "parent" && siblingPid === null) siblingPid = await waitPid("parent");
      if (opts.sibling === "peer" && !byId.has("start_p")) return sseCalls([{ id: "start_p", name: "subagent", input: { request: { action: "message", agent: "peer", message: "run", report: "never" } } }]);
      if (!byId.has("start_w")) return sseCalls([{ id: "start_w", name: "subagent", input: { request: { action: "message", agent: "worker", message: "run" } } }]);
      if (!byId.has("cancel_w")) {
        expect(await waitForCondition(() => workerReady || fail !== undefined || aborted, 10_000), `${opts.tag}: worker did not yield`).toBe(true);
        if (opts.sibling === "peer") expect(await waitForCondition(() => peerReady || fail !== undefined || aborted, 10_000), `${opts.tag}: peer did not yield`).toBe(true);
        if (fail !== undefined || aborted) return fakeGatewayFinalText("ABORT");
        return sseCalls([{ id: "cancel_w", name: "subagent", input: { request: { action: opts.cancelAction, agent: "worker" } } }]);
      }
      if (!verified) {
        verified = true;
        const hostAlive = opts.surface === "ask"
          ? () => !askDone
          : () => !acpClosed && acpProc?.pid !== undefined && processAlive(acpProc.pid);
        try { await verify(hostAlive); } catch (err) { fail ??= err; }
        held.worker.dispose();
        held.peer.release("PEER_DONE");
      }
    } catch (err) { fail ??= err; }
    return fakeGatewayFinalText("DONE");
  }, { classifierDecision: "clear", models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });

  const envOverrides = { FX_PERMISSION_MODE: "full-access", FX_TRACE: "1", FX_TRACE_LOG: f.tracePath, FX_TRACE_SCOPES: "shell,tool,subagent,interrupt" };
  try {
    if (opts.surface === "ask") {
      const res = await runAsk(["--json", "--full-access", "go"], f, gw, envOverrides);
      askDone = true;
      if (fail !== undefined) throw fail;
      expect(res.code, `${opts.tag}: exit=${res.code} stderr=${res.stderr}`).toBe(0);
      expect(verified, `${opts.tag}: verification step did not run`).toBe(true);
    } else {
      const queue = new LineQueue();
      let buf = "", rejectExit!: (err: Error) => void;
      const earlyExit = new Promise<never>((_, rej) => { rejectExit = rej; });
      earlyExit.catch(() => {});
      const proc = spawnFx(["acp"], { cwd: f.workspace, env: fxChildEnv({ NO_COLOR: "1", ...fxEnv(f, gw, envOverrides) }), stdio: ["pipe", "pipe", "pipe"] });
      acpProc = proc;
      acpExited = new Promise<void>((res) => proc.on("close", (code, sig) => { acpClosed = true; rejectExit(new Error(`${opts.tag}: acp exited (${code}/${sig}): ${acpStderr}`)); res(); }));
      proc.stderr!.on("data", (c: Buffer) => { acpStderr += c.toString(); });
      proc.stdout!.on("data", (c: Buffer) => { buf += c.toString(); const lines = buf.split("\n"); buf = lines.pop() ?? ""; for (const l of lines) if (l.trim()) queue.push(l); });
      const req = async (id: number, method: string, params: object): Promise<any> => {
        proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
        for (;;) { const msg = JSON.parse(await Promise.race([queue.next(TIMEOUT, () => new Error(`${opts.tag}: acp timeout on ${method}: ${acpStderr}`)), earlyExit])); if (msg.id === id) return msg; }
      };
      await req(1, "initialize", { protocolVersion: 1 });
      const created = await req(2, "session/new", { cwd: f.workspace, mcpServers: [] });
      const sessionId = created.result?.sessionId as string;
      expect(sessionId, `${opts.tag}: ${JSON.stringify(created)}`).toBeTruthy();
      await req(3, "session/set_mode", { sessionId, modeId: "full-access" });
      const promptRes = await req(4, "session/prompt", { sessionId, prompt: [{ type: "text", text: "go" }] });
      if (fail !== undefined) throw fail;
      expect(promptRes.result?.stopReason, `${opts.tag}: ${JSON.stringify(promptRes)}`).toBe("end_turn");
      expect(verified, `${opts.tag}: verification step did not run`).toBe(true);
      expect(!acpClosed && proc.pid !== undefined && processAlive(proc.pid), `${opts.tag}: acp server exited after prompt`).toBe(true);
    }
  } finally {
    aborted = true;
    held.worker.dispose();
    held.peer.dispose();
    if (acpProc) {
      if (!acpClosed) try { acpProc.stdin!.end(); } catch {}
      if (!(await waitForCondition(() => acpClosed, 3_000)) && !acpClosed) try { acpProc.kill("SIGKILL"); } catch {}
      await acpExited;
    }
    gw.stop();
    for (const pid of livePids) if (processAlive(pid)) try { process.kill(pid, "SIGKILL"); } catch {}
    cleanupFixture(f);
  }
}

export type ReplayedFrame = { index: number; rows: string[] };

export function replayTapeStdoutFrames(f: Fixture, tapePath: string, label: string): ReplayedFrame[] {
  const res = bunSpawnFxSync(["replay", tapePath, "--frames"], {
    cwd: f.workspace,
    env: { HOME: f.home, FX_DISABLE_KEYCHAIN: "1", FX_SOUND: "0" },
    stdout: "pipe",
    stderr: "pipe",
  });
  expect(res.exitCode, `${label}: fx replay failed: ${res.stderr.toString()}`).toBe(0);
  const out = res.stdout.toString();
  const re = /^--- frame (\d+) \((\w+), [^)]+\) ---$/gm;
  const matches = Array.from(out.matchAll(re));
  const frames: ReplayedFrame[] = [];
  let prevKey = "";
  for (let i = 0; i < matches.length; i += 1) {
    const m = matches[i]!;
    const kind = m[2]!;
    if (kind !== "stdout") continue;
    const start = (m.index ?? 0) + m[0].length;
    const end = i + 1 < matches.length ? (matches[i + 1]!.index ?? out.length) : out.length;
    const body = out.slice(start, end);
    const rows = body
      .split("\n")
      .filter((line) => line.startsWith("|") && line.endsWith("|"))
      .map((line) => line.slice(1, -1).trimEnd());
    if (rows.length === 0) continue;
    const key = rows.join("\n");
    if (key === prevKey) continue;
    prevKey = key;
    frames.push({ index: Number.parseInt(m[1]!, 10), rows });
  }
  return frames;
}

const STATUSLINE_RE = /\b(?:full access|auto|ask)\b|gpt-|claude-|gemini-|run \/login|esc esc/i;

type FooterBounds = { compTop: number; permModalOpen: boolean; composerExpanded: boolean };

function footerBounds(rows: readonly string[]): FooterBounds {
  let lastNonEmpty = rows.length - 1;
  while (lastNonEmpty >= 0 && rows[lastNonEmpty]!.trim() === "") lastNonEmpty -= 1;
  let statusRow = -1;
  for (let i = lastNonEmpty; i >= 0 && i >= lastNonEmpty - 3; i -= 1) {
    const r = rows[i]!.trim();
    if (r === "") break;
    if (STATUSLINE_RE.test(r)) statusRow = i;
  }
  if (statusRow < 0) return { compTop: rows.length, permModalOpen: false, composerExpanded: false };

  let permIdx = -1;
  for (let i = statusRow - 1; i >= 0 && i >= statusRow - 14; i -= 1) {
    if (rows[i]!.includes("Permission needed")) {
      permIdx = i;
      break;
    }
  }
  // Composer is a contiguous ┃ block sitting directly above statusRow (with a blank separator, bottom >= statusRow - 3).
  let bottom = statusRow - 1;
  while (bottom >= 0 && rows[bottom]!.trim() === "") bottom -= 1;
  if (bottom >= 0 && bottom >= statusRow - 3 && bottom < statusRow && rows[bottom]!.trimStart().startsWith("┃")) {
    let top = bottom;
    while (top > 0 && rows[top - 1]!.trimStart().startsWith("┃")) top -= 1;
    const composerExpanded = bottom - top + 1 > 1;
    if (permIdx >= 0 && permIdx < top) return { compTop: permIdx, permModalOpen: true, composerExpanded };
    return { compTop: top, permModalOpen: permIdx >= 0, composerExpanded };
  }
  if (permIdx >= 0) return { compTop: permIdx, permModalOpen: true, composerExpanded: false };
  return { compTop: statusRow, permModalOpen: false, composerExpanded: false };
}

export function composerTopRow(rows: readonly string[]): number {
  return footerBounds(rows).compTop;
}

function normalizeStableLine(line: string): string {
  return line.trim().replace(/^[●•○⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]\s+/, "• ").replace(/^└(\s+Running\b)/, "├$1");
}

function isTransientTranscriptLine(trimmed: string, raw: string): boolean {
  if (trimmed === "" || trimmed === "┃") return true;
  if (trimmed.startsWith("┋")) return true;
  if (/^[• ]\s*(?:Running|Working|Thinking|Generating|Writing|Compacting|Waiting|Stopping|Retrying)\b/.test(raw)) return true;
  if (/^[├└●•○]\s+Writing\b/.test(trimmed)) return true;
  if (/^[•●○⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]$/.test(trimmed)) return true;
  if (/^\d+[smh]\s*(?:\(|$)/.test(trimmed)) return true;
  if (/^(?:esc again|esc esc|ctrl\+|shift\+|enter to|tab to|↑|↓|queued|editing)/i.test(trimmed)) return true;
  if (/^[─━═]+$/.test(trimmed)) return true;
  return false;
}

function formatFrame(frame: ReplayedFrame): string {
  return `frame #${frame.index}:\n${frame.rows.map((r, i) => `${String(i).padStart(2, "0")}|${r}|`).join("\n")}`;
}

export function assertPendingCardFrameStability(opts: {
  frames: readonly ReplayedFrame[];
  cardMarker: string;
  label: string;
  tracePath: string;
  requireCardSeen?: boolean;
}): void {
  const { frames, cardMarker, label, tracePath, requireCardSeen = false } = opts;
  expect(frames.length, `${label}: expected replayed stdout frames\n${traceTail(tracePath)}`).toBeGreaterThan(0);
  const fullCardNeedle = `┃ ${cardMarker}`;
  let sawCard = false;

  const bounds = frames.map((frame) => footerBounds(frame.rows));
  const trackedPerFrame: Map<string, { raw: string; row: number }>[] = [];
  const firstSeen = new Map<string, number>();
  const lastSeen = new Map<string, number>();

  for (let fi = 0; fi < frames.length; fi += 1) {
    const frame = frames[fi]!;
    const { compTop } = bounds[fi]!;
    const map = new Map<string, { raw: string; row: number }>();
    for (let i = 0; i < compTop; i += 1) {
      const row = frame.rows[i]!;
      const trimmed = row.trim();
      if (row.includes(fullCardNeedle) && !row.trimStart().startsWith("┋")) {
        sawCard = true;
        if (i > 0) {
          const above = frame.rows[i - 1]!.trim();
          expect(above, `${label}: missing blank row above ${fullCardNeedle} at row ${i} (trace=${tracePath})\n${formatFrame(frame)}`).toBe("");
        }
        const liveRunning = frame.rows.slice(i + 1, compTop).find((r) => /^[• ]\s+Running\b/.test(r));
        expect(liveRunning, `${label}: stale Running live row alongside ${fullCardNeedle} (trace=${tracePath})\n${formatFrame(frame)}`).toBeUndefined();
      }
      if (isTransientTranscriptLine(trimmed, row)) continue;
      const norm = normalizeStableLine(trimmed);
      if (!map.has(norm)) map.set(norm, { raw: trimmed, row: i });
      if (!firstSeen.has(norm)) firstSeen.set(norm, fi);
      lastSeen.set(norm, fi);
    }
    trackedPerFrame.push(map);
  }
  if (requireCardSeen) {
    expect(sawCard, `${label}: never saw consumed card ${fullCardNeedle} in ${frames.length} frames (trace=${tracePath})`).toBe(true);
  }

  for (const [norm, first] of firstSeen) {
    const last = lastSeen.get(norm)!;
    if (last - first < 2) continue;
    for (let fi = first + 1; fi < last; fi += 1) {
      if (trackedPerFrame[fi]!.has(norm)) continue;
      // Allow temporary occlusion only while a permission modal is open or an expanded composer shrinks compTop below first/last.
      if (bounds[fi]!.permModalOpen) continue;
      if (bounds[fi]!.composerExpanded && bounds[fi]!.compTop < Math.max(bounds[first]!.compTop, bounds[last]!.compTop)) continue;
      const raw = trackedPerFrame[first]!.get(norm)!.raw;
      throw new Error(
        `${label}: line disappeared between frames #${frames[first]!.index} and #${frames[last]!.index} at frame #${frames[fi]!.index} (trace=${tracePath}): ${JSON.stringify(raw)}\n` +
        `FIRST ${formatFrame(frames[first]!)}\nMISSING ${formatFrame(frames[fi]!)}\nLAST ${formatFrame(frames[last]!)}`,
      );
    }
  }
}
