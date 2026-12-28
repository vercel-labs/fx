import { expect } from "bun:test";
import { execFileSync, type ChildProcess } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  fxChildEnv,
  runFx,
  type FxRunResult,
} from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import { processAlive } from "./process-alive";
import {
  endedLogLines,
  onlySessionId,
  rootSessionIds,
  savedSession,
  savedToolCallIds,
  savedToolResults,
  sessionDir,
  type SavedSession,
} from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  localCreditsEnv,
  type startDynamicFakeGateway,
  type startFakeGateway,
  type TmuxSession,
} from "./tmux-helpers";
import { contentText, stripCarriedContextNotes } from "./tool-result-json";

export const PARALLEL_TRACE_SCOPES =
  "agent,tool,worker,shell,managed-execution,interrupt,permission,session,subagent,input,mailbox";

export const DEFAULT_TIMEOUT_MS = 30_000;

export type GatewayHandle =
  | ReturnType<typeof startFakeGateway>
  | ReturnType<typeof startDynamicFakeGateway>;

export type TraceEvent = {
  raw: string;
  tsMs: number;
  scope: string;
  event: string | null;
  message: string;
  fields: Record<string, string>;
};

const TRACE_LINE_RE = /^(\d+) \[([^\]]+)\] (?:event=(\S+)(?: (.*))?|(.*))$/;
const KV_RE = /\b([A-Za-z_][A-Za-z0-9_]*)=([^\s]+)/g;

export function parseTraceLog(path: string): TraceEvent[] {
  if (!existsSync(path)) return [];
  const text = readFileSync(path, "utf8");
  const out: TraceEvent[] = [];
  for (const raw of text.split("\n")) {
    if (!raw) continue;
    const m = TRACE_LINE_RE.exec(raw);
    if (!m) continue;
    const tsMs = Number.parseInt(m[1]!, 10);
    const scope = m[2]!;
    const event = m[3] ?? null;
    const message = (m[3] !== undefined ? m[4] : m[5]) ?? "";
    const fields: Record<string, string> = {};
    for (const kv of message.matchAll(KV_RE)) {
      fields[kv[1]!] = kv[2]!;
    }
    out.push({ raw, tsMs, scope, event, message, fields });
  }
  return out;
}

export function traceEventsNamed(events: readonly TraceEvent[], name: string): TraceEvent[] {
  return events.filter((e) => e.event === name);
}

export function traceLogsContaining(events: readonly TraceEvent[], needle: string): TraceEvent[] {
  return events.filter((e) => e.event === null && e.message.includes(needle));
}

export function formatTraceDiagnostic(tracePath: string, tail = 40): string {
  const events = parseTraceLog(tracePath);
  const slice = events.slice(-tail).map((e) => e.raw);
  return `trace=${tracePath} (${slice.length}/${events.length} lines):\n${slice.join("\n")}`;
}

export interface ParallelFixture {
  root: string;
  home: string;
  workspace: string;
  markers: string;
  tracePath: string;
  stderrPath: string;
  ownedPids: Set<number>;
  pidFiles: string[];
  releaseFiles: string[];
}

export function createParallelFixture(tag: string): ParallelFixture {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-pt-${tag}-`)));
  const home = createIsolatedTestHome();
  const workspace = join(root, "workspace");
  const markers = join(workspace, ".m");
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
  mkdirSync(markers, { recursive: true });
  return {
    root,
    home,
    workspace,
    markers,
    tracePath: join(home, "fx-trace.log"),
    stderrPath: join(home, "stderr.log"),
    ownedPids: new Set<number>(),
    pidFiles: [],
    releaseFiles: [],
  };
}

export function registerPidFile(fixture: ParallelFixture, name: string): string {
  const path = join(fixture.markers, `${name}.pid`);
  if (!fixture.pidFiles.includes(path)) fixture.pidFiles.push(path);
  return path;
}

export function readPidFile(path: string): number | null {
  if (!existsSync(path)) return null;
  const raw = readFileSync(path, "utf8").trim();
  const pid = Number.parseInt(raw, 10);
  return Number.isSafeInteger(pid) && pid > 1 ? pid : null;
}

export function readCountFile(fixture: ParallelFixture, name: string): number {
  const path = join(fixture.markers, `${name}.count`);
  if (!existsSync(path)) return 0;
  return readFileSync(path, "utf8").split("\n").filter((l) => l.length > 0).length;
}

export function markerTimesMs(
  fixture: ParallelFixture,
  name: string,
): { startMs: number | null; endMs: number | null } {
  const pf = join(fixture.markers, `${name}.pid`);
  const ef = join(fixture.markers, `${name}.end`);
  return {
    startMs: existsSync(pf) ? statSync(pf).mtimeMs : null,
    endMs: existsSync(ef) ? statSync(ef).mtimeMs : null,
  };
}

export function killOwnedPids(fixture: ParallelFixture): number[] {
  for (const pf of fixture.pidFiles) {
    const pid = readPidFile(pf);
    if (pid !== null) fixture.ownedPids.add(pid);
  }
  const killed: number[] = [];
  for (const pid of fixture.ownedPids) {
    if (!processAlive(pid)) continue;
    try {
      process.kill(pid, "SIGTERM");
      killed.push(pid);
    } catch {}
  }
  if (killed.length > 0) {
    const deadline = Date.now() + 800;
    while (Date.now() < deadline && killed.some((pid) => processAlive(pid))) {
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25);
    }
    for (const pid of killed) {
      if (!processAlive(pid)) continue;
      try {
        process.kill(pid, "SIGKILL");
      } catch {}
    }
  }
  return killed;
}

export function releaseAllGates(fixture: ParallelFixture): void {
  for (const rf of fixture.releaseFiles) {
    try {
      if (!existsSync(rf)) writeFileSync(rf, "go\n");
    } catch {}
  }
}

export function cleanupParallelFixture(fixture: ParallelFixture): void {
  releaseAllGates(fixture);
  killOwnedPids(fixture);
  try {
    cleanupIsolatedTestHome(fixture.home);
  } catch {}
  try {
    rmSync(fixture.root, { recursive: true, force: true });
  } catch {}
}

/**
 * Shell command that records PID, increments `.count`, touches `.ready`, waits for all
 * `peerNames` `.ready` files up to `maxWaitSteps * 50ms` (default 50 = 2.5s), prints
 * `token`, and touches `.end`. Bounded wait ensures serial baseline exits cleanly.
 */
export function barrierShellCommand(
  fixture: ParallelFixture,
  name: string,
  peerNames: readonly string[],
  token: string,
  maxWaitSteps = 50,
): string {
  registerPidFile(fixture, name);
  const checks = peerNames.map((p) => `[ -f .m/${p}.ready ]`).join(" && ");
  return (
    `printf %s $$ > .m/${name}.pid; echo x >> .m/${name}.count; : > .m/${name}.ready; ` +
    `i=0; while [ $i -lt ${maxWaitSteps} ]; do if ${checks}; then : > .m/${name}.barrier_ok; break; fi; sleep 0.05; i=$((i+1)); done; ` +
    `echo ${token}; : > .m/${name}.end`
  );
}

/**
 * Shell command that records PID, `.count`, and `.ready`, then waits until
 * `.m/<releaseFileName>` exists (or `maxWaitSteps * 50ms` elapses), prints `token`,
 * and touches `.end`.
 */
export function gatedShellCommand(
  fixture: ParallelFixture,
  name: string,
  releaseFileName: string,
  token: string,
  maxWaitSteps = 200,
): { command: string; releasePath: string } {
  registerPidFile(fixture, name);
  const releasePath = join(fixture.markers, releaseFileName);
  if (!fixture.releaseFiles.includes(releasePath)) fixture.releaseFiles.push(releasePath);
  const command =
    `printf %s $$ > .m/${name}.pid; echo x >> .m/${name}.count; : > .m/${name}.ready; ` +
    `i=0; while [ $i -lt ${maxWaitSteps} ] && [ ! -f .m/${releaseFileName} ]; do sleep 0.05; i=$((i+1)); done; ` +
    `echo ${token}; : > .m/${name}.end`;
  return { command, releasePath };
}

export function fastShellCommand(fixture: ParallelFixture, name: string, token: string): string {
  registerPidFile(fixture, name);
  return `printf %s $$ > .m/${name}.pid; echo x >> .m/${name}.count; echo ${token}; : > .m/${name}.end`;
}

export function fxTestEnv(
  fixture: ParallelFixture,
  gateway: GatewayHandle,
  overrides: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: "fake-deferred-shell-key",
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_UPGRADE_BASE_URL: `${gateway.baseUrl}/upgrade`,
    FX_TRACE_LOG: fixture.tracePath,
    FX_TRACE_SCOPES: PARALLEL_TRACE_SCOPES,
    ...overrides,
  };
}

export function sseToolCalls(
  calls: ReadonlyArray<{ id: string; name: string; input: Record<string, unknown> }>,
  text?: string,
): Response {
  const events: object[] = [];
  if (text) events.push({ type: "text-delta", id: "t1", delta: text });
  for (const c of calls) {
    events.push({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input });
  }
  events.push({
    type: "finish",
    finishReason: { unified: "tool-calls", raw: "tool-calls" },
    usage: { inputTokens: { total: 12 }, outputTokens: { total: 10 } },
  });
  return fakeGatewaySse(events);
}

export type GatewayToolResult = {
  toolCallId: string;
  toolName: string;
  outputText: string;
  outputType: string;
  rawOutput: unknown;
};

export function extractGatewayToolResults(rawBody: string): GatewayToolResult[] {
  const parsed = JSON.parse(rawBody);
  const prompt = Array.isArray(parsed.prompt) ? parsed.prompt : [];
  const out: GatewayToolResult[] = [];
  for (const msg of prompt) {
    if (!msg || msg.role !== "tool" || !Array.isArray(msg.content)) continue;
    for (const part of msg.content) {
      if (!part || part.type !== "tool-result") continue;
      const rawOutput = part.output;
      const outputType =
        rawOutput && typeof rawOutput === "object" && typeof rawOutput.type === "string"
          ? rawOutput.type
          : typeof rawOutput;
      out.push({
        toolCallId: String(part.toolCallId ?? ""),
        toolName: String(part.toolName ?? ""),
        outputText: stripCarriedContextNotes(contentText(rawOutput)),
        outputType,
        rawOutput,
      });
    }
  }
  return out;
}

export function extractGatewayToolCallIds(rawBody: string): string[] {
  const parsed = JSON.parse(rawBody);
  const prompt = Array.isArray(parsed.prompt) ? parsed.prompt : [];
  const ids: string[] = [];
  for (const msg of prompt) {
    if (!msg || msg.role !== "assistant" || !Array.isArray(msg.content)) continue;
    for (const part of msg.content) {
      if (part && part.type === "tool-call" && typeof part.toolCallId === "string") {
        ids.push(part.toolCallId);
      }
    }
  }
  return ids;
}

export function lastUserText(rawBody: string): string {
  const parsed = JSON.parse(rawBody);
  const prompt = Array.isArray(parsed.prompt) ? parsed.prompt : [];
  for (let i = prompt.length - 1; i >= 0; i -= 1) {
    if (prompt[i]?.role === "user") return contentText(prompt[i].content);
  }
  return "";
}

export function isSubagentRequest(rawBody: string): string | null {
  try {
    const parsed = JSON.parse(rawBody);
    const prompt = Array.isArray(parsed.prompt) ? parsed.prompt : [];
    for (const msg of prompt) {
      if (msg?.role !== "system" && msg?.role !== "user") continue;
      const m = /You are the subagent "([^"]+)"/.exec(contentText(msg.content));
      if (m) return m[1]!;
    }
  } catch {
    const m = /You are the subagent (?:\\"|")([^"\\]+)(?:\\"|")/.exec(rawBody);
    if (m) return m[1]!;
  }
  return null;
}

export type ExpectedCallBinding = {
  id: string;
  toolName: string;
  outputIncludes?: string | readonly string[];
  expectSuccess?: boolean;
};

/**
 * Dual-verifies 1:1 call_id -> { toolName, output } binding in BOTH the next gateway
 * request AND the saved v2 session (`fx session --id <id> --json` + `endedLogLines`).
 * Rejects duplicate, missing, or unexpected extra tool results.
 */
export async function assertSavedAndRequestCallIdsMatch(opts: {
  home: string;
  sessionId?: string;
  requestBody: string;
  expected: readonly ExpectedCallBinding[];
  forbidNotExecuted?: boolean;
  exactCount?: boolean;
  label?: string;
}): Promise<{ session: SavedSession; gwMap: Map<string, GatewayToolResult> }> {
  const { home, requestBody, expected, forbidNotExecuted = true, exactCount = true, label = "step" } = opts;
  const expectedIds = expected.map((e) => e.id);
  const gwResults = extractGatewayToolResults(requestBody);
  const gwIds = gwResults.map((r) => r.toolCallId);

  expect(gwIds.length, `${label}: duplicate gateway tool-result ids (${gwIds.join(",")})`).toBe(
    new Set(gwIds).size,
  );
  if (exactCount) {
    expect(
      gwIds.length,
      `${label}: unexpected gateway tool-result count (got [${gwIds.join(",")}], expected [${expectedIds.join(",")}])`,
    ).toBe(expected.length);
  }
  const gwMap = new Map<string, GatewayToolResult>(gwResults.map((r) => [r.toolCallId, r]));

  for (const exp of expected) {
    const got = gwMap.get(exp.id);
    expect(got, `${label}: gateway missing tool-result for ${exp.id}`).toBeDefined();
    expect(got!.toolName, `${label}: gateway wrong toolName for ${exp.id}`).toBe(exp.toolName);
    if (exp.expectSuccess) {
      expect(
        got!.outputType,
        `${label}: gateway expected non-error outputType for ${exp.id}, got ${got!.outputType}: ${got!.outputText}`,
      ).not.toMatch(/^error|execution-denied/);
    }
    if (forbidNotExecuted) {
      expect(got!.outputText, `${label}: gateway output for ${exp.id} said not executed`).not.toMatch(
        /not executed/i,
      );
    }
    if (exp.outputIncludes !== undefined) {
      const needles = typeof exp.outputIncludes === "string" ? [exp.outputIncludes] : exp.outputIncludes;
      for (const needle of needles) {
        expect(
          got!.outputText,
          `${label}: gateway output for ${exp.id} missing ${JSON.stringify(needle)}`,
        ).toContain(needle);
      }
    }
  }

  const gwAllCallIds = extractGatewayToolCallIds(requestBody);
  for (const id of expectedIds) {
    expect(gwAllCallIds, `${label}: gateway missing assistant tool-call ${id}`).toContain(id);
  }

  const sid = opts.sessionId ?? rootSessionIds(home)[0] ?? onlySessionId(home);
  const rawLines = endedLogLines(home, sid);
  expect(rawLines.length, `${label}: saved v2 log.jsonl is empty`).toBeGreaterThan(0);

  const session = await savedSession(home, sid);
  const savedCallIds = savedToolCallIds(session.history);
  const savedResults = savedToolResults(session.history);
  const savedResultIds = savedResults.map((r) => String(r.tool_call_id ?? ""));

  expect(savedResultIds.length, `${label}: duplicate saved tool_result ids`).toBe(
    new Set(savedResultIds).size,
  );
  if (exactCount) {
    expect(
      savedResultIds.length,
      `${label}: unexpected saved tool_result count (got [${savedResultIds.join(",")}], expected [${expectedIds.join(",")}])`,
    ).toBe(expected.length);
  }
  const savedMap = new Map<string, any>(savedResults.map((r) => [String(r.tool_call_id ?? ""), r]));

  for (const exp of expected) {
    expect(savedCallIds, `${label}: saved history missing tool_call ${exp.id}`).toContain(exp.id);
    const sr = savedMap.get(exp.id);
    expect(sr, `${label}: saved history missing tool_result ${exp.id}`).toBeDefined();
    if (typeof sr.tool_name === "string" && sr.tool_name.length > 0) {
      expect(sr.tool_name, `${label}: saved wrong tool_name for ${exp.id}`).toBe(exp.toolName);
    }
    if (exp.expectSuccess && typeof sr.status === "string") {
      expect(sr.status, `${label}: saved status failed for ${exp.id}`).not.toBe("failure");
    }
    const savedOut = typeof sr.output === "string" ? sr.output : contentText(sr.output);
    if (forbidNotExecuted) {
      expect(savedOut, `${label}: saved output for ${exp.id} said not executed`).not.toMatch(
        /not executed/i,
      );
    }
    if (exp.outputIncludes !== undefined) {
      const needles = typeof exp.outputIncludes === "string" ? [exp.outputIncludes] : exp.outputIncludes;
      for (const needle of needles) {
        expect(savedOut, `${label}: saved output for ${exp.id} missing ${JSON.stringify(needle)}`).toContain(
          needle,
        );
      }
    }
  }

  return { session, gwMap };
}

/**
 * White-box trace assertion: confirms FX_TRACE_LOG is non-empty, contains zero
 * `invalid_context` auto-review failures, and records an `execution_result`
 * (or `aborted_tool_persisted` when `allowAborted` is true) for every `call_id`.
 */
export function assertEveryCallTraced(
  tracePath: string,
  expectedCallIds: readonly string[],
  opts: { allowAborted?: boolean; label?: string } = {},
): TraceEvent[] {
  const { allowAborted = false, label = "trace" } = opts;
  const events = parseTraceLog(tracePath);
  const diag = formatTraceDiagnostic(tracePath);
  expect(events.length, `${label}: FX_TRACE_LOG is empty (${tracePath})`).toBeGreaterThan(0);
  const invalidCtx = events.filter((e) => e.raw.includes("invalid_context"));
  expect(invalidCtx.length, `${label}: unexpected invalid_context\n${diag}`).toBe(0);

  const settled = new Set(
    traceEventsNamed(events, "execution_result").map((e) => e.fields.call_id).filter(Boolean),
  );
  if (allowAborted) {
    for (const e of traceEventsNamed(events, "aborted_tool_persisted")) {
      if (e.fields.call_id) settled.add(e.fields.call_id);
    }
  }
  for (const id of expectedCallIds) {
    expect(settled.has(id), `${label}: call_id ${id} missing from FX_TRACE_LOG execution_result\n${diag}`).toBe(true);
  }
  return events;
}


/**
 * Asserts every call in `startedIds` emitted `execution_start` in `FX_TRACE_LOG`
 * before the earliest `execution_result` among `beforeResultOfIds`.
 */
export function assertExecutionStartOverlap(
  events: readonly TraceEvent[],
  startedIds: readonly string[],
  beforeResultOfIds: readonly string[],
  tracePath: string,
  label: string,
): void {
  const diag = formatTraceDiagnostic(tracePath);
  let maxStartIdx = -1;
  let maxStartId = "";
  for (const id of startedIds) {
    const idx = events.findIndex((e) => e.event === "execution_start" && e.fields.call_id === id);
    expect(idx, `${label}: missing execution_start for ${id}\n${diag}`).toBeGreaterThanOrEqual(0);
    if (idx > maxStartIdx) {
      maxStartIdx = idx;
      maxStartId = id;
    }
  }
  let minResultIdx = Number.POSITIVE_INFINITY;
  let minResultId = "";
  for (const id of beforeResultOfIds) {
    const idx = events.findIndex((e) => e.event === "execution_result" && e.fields.call_id === id);
    expect(idx, `${label}: missing execution_result for ${id}\n${diag}`).toBeGreaterThanOrEqual(0);
    if (idx < minResultIdx) {
      minResultIdx = idx;
      minResultId = id;
    }
  }
  expect(
    maxStartIdx,
    `${label}: expected execution_start(${maxStartId}) @ ${maxStartIdx} < execution_result(${minResultId}) @ ${minResultIdx}\n${diag}`,
  ).toBeLessThan(minResultIdx);
}

export function dirSizeBytes(dir: string): number {
  if (!existsSync(dir)) return 0;
  let total = 0;
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) total += dirSizeBytes(full);
    else if (entry.isFile()) total += statSync(full).size;
  }
  return total;
}

export function measureSessionDiskBytes(
  home: string,
  sessionId: string,
): { logBytes: number; totalBytes: number } {
  const dir = sessionDir(home, sessionId);
  const logPath = join(dir, "log.jsonl");
  return {
    logBytes: existsSync(logPath) ? statSync(logPath).size : 0,
    totalBytes: dirSizeBytes(dir),
  };
}

export function sampleRssKb(pid: number): number | null {
  if (!processAlive(pid)) return null;
  try {
    const out = execFileSync("ps", ["-o", "rss=", "-p", String(pid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      timeout: 5_000,
    }).trim();
    const kb = Number.parseInt(out, 10);
    return Number.isSafeInteger(kb) && kb >= 0 ? kb : null;
  } catch {
    return null;
  }
}

export async function maybeSaveScreen(name: string, session: TmuxSession): Promise<void> {
  const dir = process.env.FX_SAVE_SCREEN_DIR;
  if (!dir) return;
  try {
    mkdirSync(dir, { recursive: true });
    const pane = await session.capturePane();
    const ansi = await session.capturePaneEscapes();
    const scrollback = await session.captureFullScrollback();
    writeFileSync(join(dir, `${name}.txt`), pane);
    writeFileSync(join(dir, `${name}.ansi`), ansi);
    writeFileSync(join(dir, `${name}.scrollback.txt`), scrollback);
  } catch {}
}

export function readStderr(fixture: ParallelFixture): string {
  return existsSync(fixture.stderrPath) ? readFileSync(fixture.stderrPath, "utf8") : "";
}

export async function runFxAsk(
  args: string[],
  fixture: ParallelFixture,
  gateway: GatewayHandle,
  envOverrides: Record<string, string | undefined> = {},
  timeoutMs = DEFAULT_TIMEOUT_MS,
): Promise<FxRunResult> {
  return runFx(["ask", ...args], {
    cwd: fixture.workspace,
    env: fxTestEnv(fixture, gateway, envOverrides),
    timeoutMs,
  });
}

export function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Minimal JSON-RPC stdio client for `fx acp`, reusing `spawnFx` and `LineQueue`. */
export class MinimalAcpClient {
  private readonly proc: ChildProcess;
  private readonly queue = new LineQueue();
  private readonly decoder = new TextDecoder();
  private buffer = "";
  private nextId = 1;
  private stderrBuf = "";
  readonly messages: any[] = [];

  private constructor(proc: ChildProcess) {
    this.proc = proc;
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += this.decoder.decode(chunk, { stream: true });
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        this.queue.push(line);
      }
    });
    proc.stderr!.on("data", (chunk: Buffer) => {
      this.stderrBuf += chunk.toString("utf8");
    });
  }

  static start(
    fixture: ParallelFixture,
    gateway: GatewayHandle,
    envOverrides: Record<string, string | undefined> = {},
  ): MinimalAcpClient {
    const childEnv = fxChildEnv(fxTestEnv(fixture, gateway, { NO_COLOR: "1", ...envOverrides }));
    const proc = spawnFx(["acp"], {
      cwd: fixture.workspace,
      env: localCreditsEnv(childEnv),
      stdio: ["pipe", "pipe", "pipe"],
    });
    return new MinimalAcpClient(proc);
  }

  get stderr(): string {
    return this.stderrBuf;
  }

  async request(method: string, params: Record<string, unknown>, timeoutMs = DEFAULT_TIMEOUT_MS): Promise<any> {
    const id = this.nextId++;
    this.proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const remaining = Math.max(10, deadline - Date.now());
      const line = await this.queue.next(remaining);
      if (line === null) break;
      const msg = JSON.parse(line);
      this.messages.push(msg);
      if (msg.id === id) return msg;
    }
    throw new Error(
      `ACP request ${method} (id=${id}) timed out after ${timeoutMs}ms; stderr=${this.stderrBuf.slice(-400)}`,
    );
  }

  async close(): Promise<number | null> {
    try {
      this.proc.stdin?.end();
    } catch {}
    return new Promise<number | null>((resolve) => {
      if (this.proc.exitCode !== null || this.proc.signalCode !== null) {
        resolve(this.proc.exitCode);
        return;
      }
      const timer = setTimeout(() => {
        try {
          this.proc.kill("SIGTERM");
        } catch {}
        const killTimer = setTimeout(() => {
          try {
            this.proc.kill("SIGKILL");
          } catch {}
          resolve(this.proc.exitCode);
        }, 1500);
        this.proc.once("exit", (code) => {
          clearTimeout(killTimer);
          resolve(code);
        });
      }, 2000);
      this.proc.once("exit", (code) => {
        clearTimeout(timer);
        resolve(code);
      });
    });
  }
}
