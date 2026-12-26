// Runtime driver for tests/tla/acp/AcpCompaction.tla: runs the built `fx acp`
// against a local fake Gateway across capability modes (`session.compaction` +
// `session.notices`, `session.notices` only, plain) and a cross-`session/resume`
// lifecycle (failed `/compact`, completed `/compact`, reconnect via
// `session/resume`, completed `/compact`, then `session/load`), and has TLC
// check every observed session trace through tests/tla/acp/AcpCompactionTrace.tla.
//
//   bun tests/tla/drivers/acp/compaction/driver.ts    # after zig build
//
// FX_TLA_BIN names another binary. No live model calls: every fx process gets
// its environment written out in full, with a fake key and the fake Gateway's
// URLs.
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fakeGatewaySse, startDynamicFakeGateway } from "../../../../e2e/tmux-helpers";
import { REPO_ROOT, fxBin, outDir, runTlc, sha256File, tlcToolchain, writeJson } from "../../lib/tlc";

const SPEC_DIR = join(REPO_ROOT, "tests", "tla", "acp");
const MODEL = "openai/gpt-5";
const SPECS = ["AcpCompaction.tla", "AcpCompactionTrace.tla"];
const DONE_LINE = /^Context compacted \([0-9hms]+\)$/;
const LIVE_COMPACTION_ID = /^compaction-(\d+)-([0-9a-f]{16})$/;
const REPLAY_COMPACTION_ID = /^compaction-(\d+)$/;
const SUMMARY_SENTINEL = "HIDDEN_COMPACTION_SUMMARY_SENTINEL";

// --------------------------------------------------------------- ACP client --

class Acp {
  private buffer = "";
  private lines: any[] = [];
  private waiters: Array<() => void> = [];
  private nextId = 1;
  stderr = "";
  readonly exited: Promise<number>;

  constructor(readonly proc: ReturnType<typeof Bun.spawn>, private readonly log: object[]) {
    this.exited = proc.exited.then((code) => {
      for (const waiter of this.waiters.splice(0)) waiter();
      return code;
    });
    (async () => {
      const decoder = new TextDecoder();
      for await (const chunk of proc.stdout as ReadableStream<Uint8Array>) {
        this.buffer += decoder.decode(chunk, { stream: true });
        const parts = this.buffer.split("\n");
        this.buffer = parts.pop() ?? "";
        for (const line of parts) if (line.trim()) this.lines.push(JSON.parse(line));
        for (const waiter of this.waiters.splice(0)) waiter();
      }
    })();
    (async () => {
      const decoder = new TextDecoder();
      for await (const chunk of proc.stderr as ReadableStream<Uint8Array>) this.stderr += decoder.decode(chunk, { stream: true });
    })();
  }

  async call(method: string, params: Record<string, unknown>, timeoutMs = 60_000): Promise<{ response: any; notes: any[] }> {
    const id = this.nextId++;
    this.log.push({ dir: "out", id, method, params });
    const stdin = this.proc.stdin as any;
    stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    stdin.flush?.();
    const notes: any[] = [];
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const message = this.lines.shift();
      if (!message) {
        await new Promise<void>((wake) => { this.waiters.push(wake); setTimeout(wake, 250); });
        continue;
      }
      this.log.push({ dir: "in", ...message });
      if ("method" in message && "id" in message) {
        stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: message.id, result: { outcome: { outcome: "cancelled" } } })}\n`);
        continue;
      }
      if (message.id === id) return { response: message, notes };
      if (message.method === "session/update") notes.push(message.params?.update);
    }
    throw new Error(`no response to ${method} within ${timeoutMs} ms: ${this.stderr}`);
  }

  async close(): Promise<number> {
    (this.proc.stdin as any).end();
    const timer = setTimeout(() => this.proc.kill("SIGKILL"), 5_000);
    const code = await this.exited;
    clearTimeout(timer);
    return code;
  }
}

// ------------------------------------------------------------- abstraction --

export type TraceEvent =
  | { kind: "assistant"; same: boolean }
  | { kind: "compaction_update"; id: [number, number]; status: string; rawId?: string }
  | { kind: "notice" }
  | { kind: "message"; same: boolean }
  | { kind: "resume" }
  | { kind: "reload"; ids: number[] };

class TraceRecorder {
  readonly events: TraceEvent[] = [];
  readonly liveRawIds = new Set<string>();
  readonly problems: string[] = [];
  private readonly nonces = new Map<string, number>();
  private lastMessageId: string | null = null;

  private nonceEpoch(nonce: string): number {
    let epoch = this.nonces.get(nonce);
    if (epoch === undefined) {
      epoch = this.nonces.size + 1;
      this.nonces.set(nonce, epoch);
    }
    return epoch;
  }

  recordLive(updates: any[]): void {
    for (const update of updates) {
      if (!update) continue;
      if (update.sessionUpdate === "compaction_update") {
        if ("summary" in update) this.problems.push(`live compaction_update carried summary: ${JSON.stringify(update)}`);
        const rawId = String(update.compactionId ?? "");
        const match = LIVE_COMPACTION_ID.exec(rawId);
        let pair: [number, number];
        if (match) {
          pair = [Number(match[1]), this.nonceEpoch(match[2]!)];
        } else {
          const fallback = REPLAY_COMPACTION_ID.exec(rawId);
          pair = [fallback ? Number(fallback[1]) : 0, 0];
          this.problems.push(`live compactionId ${JSON.stringify(rawId)} does not match compaction-<N>-<16-hex-nonce>`);
        }
        this.liveRawIds.add(rawId);
        this.events.push({ kind: "compaction_update", id: pair, status: String(update.status ?? ""), rawId });
      } else if (update.sessionUpdate === "notice") {
        const title = String(update.title ?? "").trim();
        if (DONE_LINE.test(title)) {
          if (update.severity !== "info") this.problems.push(`compaction done notice had severity ${JSON.stringify(update.severity)}, expected info`);
          this.events.push({ kind: "notice" });
        }
      } else if (update.sessionUpdate === "agent_message_chunk") {
        const text = String(update.content?.text ?? "");
        const trimmed = text.trim();
        if (trimmed === "") continue;
        const messageId = typeof update.messageId === "string" ? update.messageId : null;
        const same = this.lastMessageId !== null && messageId !== null && messageId === this.lastMessageId;
        this.lastMessageId = messageId;
        if (DONE_LINE.test(trimmed)) {
          this.events.push({ kind: "message", same });
        } else if (!trimmed.includes("saved thinking")) {
          this.events.push({ kind: "assistant", same });
        }
      }
    }
  }

  recordResume(notes: any[]): void {
    if (notes.some((u) => u?.sessionUpdate === "compaction_update")) {
      this.problems.push("session/resume replayed compaction_update");
    }
    this.lastMessageId = null;
    this.events.push({ kind: "resume" });
  }

  recordReload(updates: any[]): void {
    const ids: number[] = [];
    for (const update of updates) {
      if (!update) continue;
      if (update.sessionUpdate === "compaction_update") {
        if ("summary" in update) this.problems.push(`replayed compaction_update carried summary: ${JSON.stringify(update)}`);
        if (update.status !== "completed") this.problems.push(`replayed compaction_update had status ${JSON.stringify(update.status)}, expected completed`);
        const rawId = String(update.compactionId ?? "");
        const match = REPLAY_COMPACTION_ID.exec(rawId);
        if (!match) {
          this.problems.push(`replayed compactionId ${JSON.stringify(rawId)} does not match compaction-<N>`);
          ids.push(0);
        } else {
          ids.push(Number(match[1]));
        }
      } else if (update.sessionUpdate === "notice" && DONE_LINE.test(String(update.title ?? "").trim())) {
        this.problems.push("session/load replayed a done notice");
      } else if (update.sessionUpdate === "agent_message_chunk" && DONE_LINE.test(String(update.content?.text ?? "").trim())) {
        this.problems.push("session/load replayed a done line as agent text");
      }
    }
    this.events.push({ kind: "reload", ids });
  }
}

// ---------------------------------------------------------------- scenarios --

type Scenario = {
  name: string;
  compaction: boolean;
  notices: boolean;
  kind: "auto" | "resume";
};

const SCENARIOS: Scenario[] = [
  { name: "auto-compaction-and-notices", compaction: true, notices: true, kind: "auto" },
  { name: "auto-notices-only", compaction: false, notices: true, kind: "auto" },
  { name: "auto-plain", compaction: false, notices: false, kind: "auto" },
  { name: "resume-lifecycle", compaction: true, notices: true, kind: "resume" },
];

function textReply(text: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "t1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function toolCallReply(id: string, name: string, input: Record<string, unknown>): Response {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName: name, input },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool_calls" } },
  ]);
}

async function runScenario(scenario: Scenario, binary: string, dir: string) {
  mkdirSync(dir, { recursive: true });
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-acp-compaction-${scenario.name}-`)));
  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const workspace = join(root, "workspace");
  mkdirSync(join(fxHome, "skills"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  writeFileSync(join(workspace, "notes.txt"), "ACP_COMPACTION_DRIVER_LINE\n".repeat(3_500));
  writeFileSync(join(fxHome, "settings.json"), `${JSON.stringify({ session_titles: false, models: { gateway: MODEL } })}\n`, { mode: 0o600 });

  const large = "ACP_LARGE_REPLY\n" + "historical reference line, not new completed work.\n".repeat(2_400);
  let turnReplies = 0;
  let resumeSummaryMode: "fail" | "ok" = "fail";
  const gateway = startDynamicFakeGateway((body) => {
    const parsed = JSON.parse(body);
    if (scenario.kind === "auto") {
      if (parsed.toolChoice?.type === "none") return textReply(SUMMARY_SENTINEL);
      turnReplies += 1;
      return textReply(turnReplies <= 2 ? large : "ACP_AFTER_SECOND_COMPACTION");
    }
    if (body.includes("You write compaction notes")) {
      if (resumeSummaryMode === "fail") {
        return new Response(JSON.stringify({ error: { message: "bad summary request" } }), {
          status: 400,
          headers: { "content-type": "application/json" },
        });
      }
      return textReply(SUMMARY_SENTINEL);
    }
    turnReplies += 1;
    if (turnReplies === 1) return toolCallReply("read_1", "read_file", { path: "notes.txt" });
    if (turnReplies === 2) return textReply("Read notes first.");
    if (turnReplies === 3) return textReply("Second reply.");
    if (turnReplies === 4) return toolCallReply("read_2", "read_file", { path: "notes.txt" });
    if (turnReplies === 5) return textReply("Read notes after resume.");
    return textReply("Fourth reply.");
  }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }] });

  const env: Record<string, string> = {
    HOME: home,
    PATH: "/usr/bin:/bin",
    TMPDIR: tmpdir(),
    FX_HOME: fxHome,
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    NO_COLOR: "1",
    AI_GATEWAY_API_KEY: "fake-acp-compaction-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    ...(scenario.kind === "auto" ? { FX_AUTO_COMPACT_PERCENT: "20" } : {}),
  };

  const sessionCaps: Record<string, unknown> = {};
  if (scenario.compaction) sessionCaps.compaction = {};
  if (scenario.notices) sessionCaps.notices = {};
  const capabilities = Object.keys(sessionCaps).length > 0 ? { session: sessionCaps } : {};

  const log: object[] = [];
  const exits: number[] = [];
  const recorder = new TraceRecorder();
  const spawn = () => new Acp(Bun.spawn([binary, "acp"], { cwd: workspace, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" }), log);
  let stderr = "";
  let error: string | null = null;
  let acp = spawn();
  let sessionId = "";
  let liveWire = "";
  let reloadWire = "";
  try {
    await acp.call("initialize", { protocolVersion: 1, clientCapabilities: capabilities });
    const created = await acp.call("session/new", { cwd: workspace, mcpServers: [] });
    sessionId = String(created.response.result?.sessionId ?? "");
    if (!sessionId) throw new Error(`session/new failed: ${JSON.stringify(created.response)}`);
    await acp.call("session/set_mode", { sessionId, modeId: "auto" });

    const runTurn = async (text: string, expectRpcError = false) => {
      const res = await acp.call("session/prompt", { sessionId, prompt: [{ type: "text", text }] }, 120_000);
      if (expectRpcError) {
        if (!res.response.error) throw new Error(`expected JSON-RPC error for ${text}, got ${JSON.stringify(res.response)}`);
      } else if (res.response.error) {
        throw new Error(`session/prompt ${JSON.stringify(text)} failed: ${JSON.stringify(res.response.error)}`);
      }
      liveWire += JSON.stringify(res.notes);
      recorder.recordLive(res.notes);
      return res;
    };

    if (scenario.kind === "auto") {
      await runTurn("Write the first large reply.");
      await runTurn("Write the second large reply.");
      await runTurn("Finish up.");
    } else {
      await runTurn("Read notes.txt.");
      await runTurn("Short follow-up.");
      resumeSummaryMode = "fail";
      await runTurn("/compact", true);
      resumeSummaryMode = "ok";
      await runTurn("/compact");
      stderr += acp.stderr;
      exits.push(await acp.close());

      // Connection 2: reopen via session/resume (no replay) and compact again.
      acp = spawn();
      await acp.call("initialize", { protocolVersion: 1, clientCapabilities: capabilities });
      const resumed = await acp.call("session/resume", { sessionId, cwd: workspace, mcpServers: [] });
      if (resumed.response.error) throw new Error(`session/resume failed: ${JSON.stringify(resumed.response.error)}`);
      await acp.call("session/set_mode", { sessionId, modeId: "auto" });
      recorder.recordResume(resumed.notes);

      await runTurn("Read notes.txt again.");
      await runTurn("Another follow-up.");
      await runTurn("/compact");
    }

    stderr += acp.stderr;
    exits.push(await acp.close());

    // Final connection: session/load replays saved compactions iff session.compaction.
    acp = spawn();
    await acp.call("initialize", { protocolVersion: 1, clientCapabilities: capabilities });
    const loaded = await acp.call("session/load", { sessionId, cwd: workspace, mcpServers: [] });
    if (loaded.response.error) throw new Error(`session/load failed: ${JSON.stringify(loaded.response.error)}`);
    reloadWire = JSON.stringify(loaded.notes);
    recorder.recordReload(loaded.notes);
  } catch (caught) {
    error = caught instanceof Error ? caught.message : String(caught);
  } finally {
    stderr += acp.stderr;
    exits.push(await acp.close());
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }

  if (liveWire.includes(SUMMARY_SENTINEL)) recorder.problems.push("live notifications leaked compaction summary sentinel");
  if (reloadWire.includes(SUMMARY_SENTINEL)) recorder.problems.push("session/load notifications leaked compaction summary sentinel");
  // An empty sequence of compactions is legal in the spec, but each scenario
  // here must complete two. Check the stimulus before validating the trace.
  const completions = recorder.events.filter((event) =>
    event.kind === "notice" || event.kind === "message" ||
    (event.kind === "compaction_update" && event.status === "completed")
  );
  if (completions.length !== 2) recorder.problems.push(`expected 2 live completions, got ${completions.length}`);
  if (scenario.kind === "resume" && recorder.liveRawIds.size !== 3) {
    recorder.problems.push(`expected 3 distinct live compactionIds across resume, got ${recorder.liveRawIds.size}: ${[...recorder.liveRawIds].join(", ")}`);
  }

  writeJson(join(dir, "trace.json"), recorder.events);
  writeJson(join(dir, "result.json"), { scenario, exits, stderr, error, liveRawIds: [...recorder.liveRawIds], problems: recorder.problems });
  writeFileSync(join(dir, "acp.jsonl"), log.map((entry) => JSON.stringify(entry)).join("\n") + "\n");
  return { events: recorder.events, problems: recorder.problems, exits, stderr, error, liveRawIds: [...recorder.liveRawIds] };
}

// ---------------------------------------------------------------- TLC side --

const tla = (value: string) => JSON.stringify(value);

function obsModule(events: TraceEvent[], compaction: boolean, notices: boolean): string {
  const resumes = events.filter((e) => e.kind === "resume").length;
  const texts = events.filter((e) => e.kind === "assistant").length;
  const maxOps = Math.max(events.length + 2, 6);
  const maxConns = Math.max(resumes + 1, 2);
  const maxTexts = Math.max(texts + 1, 2);
  const record = (e: TraceEvent) => {
    const id = e.kind === "compaction_update" ? `<<${e.id[0]}, ${e.id[1]}>>` : "<<0, 0>>";
    const status = e.kind === "compaction_update" ? tla(e.status) : '"-"';
    const same = e.kind === "assistant" || e.kind === "message" ? (e.same ? "TRUE" : "FALSE") : "FALSE";
    const ids = e.kind === "reload" ? `<<${e.ids.join(", ")}>>` : "<<>>";
    return `[kind |-> ${tla(e.kind)}, id |-> ${id}, status |-> ${status}, same |-> ${same}, ids |-> ${ids}]`;
  };
  return [
    "--------------------------- MODULE AcpCompactionObs ---------------------------",
    "(* Generated from one observed fx acp session. *)",
    `Compaction == ${compaction ? "TRUE" : "FALSE"}`,
    `Notices == ${notices ? "TRUE" : "FALSE"}`,
    `TMaxOps == ${maxOps}`,
    `TMaxConns == ${maxConns}`,
    `TMaxTexts == ${maxTexts}`,
    "TraceLog == <<",
    events.map((e) => `  ${record(e)}`).join(",\n"),
    ">>",
    "=============================================================================",
    "",
  ].join("\n");
}

const TRACE_CFG = [
  "CONSTANTS",
  '    Mode = "fixed"',
  "    MaxOps <- TMaxOps",
  "    MaxConns <- TMaxConns",
  "    MaxTexts <- TMaxTexts",
  "INIT TraceInit",
  "NEXT TraceNext",
  "INVARIANT NotDone",
  "VIEW TraceView",
  "CHECK_DEADLOCK FALSE",
  "",
].join("\n");

type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";

async function validate(events: TraceEvent[], compaction: boolean, notices: boolean, dir: string) {
  mkdirSync(dir, { recursive: true });
  if (events.length === 0) return { verdict: "TOOL_ERROR" as Verdict, states: null };
  writeFileSync(join(dir, "AcpCompactionObs.tla"), obsModule(events, compaction, notices));
  writeFileSync(join(dir, "AcpCompactionTrace.cfg"), TRACE_CFG);
  const run = await runTlc(dir, "AcpCompactionTrace.tla", "AcpCompactionTrace.cfg", SPECS, SPEC_DIR);
  const finalIndex = [...run.output.matchAll(/\/\\ i = (\d+)/g)].map((match) => Number(match[1])).at(-1) ?? null;
  let verdict: Verdict = "TOOL_ERROR";
  if (run.exitCode === 12 && run.violated === "NotDone" && finalIndex === events.length) verdict = "ACCEPTED";
  else if (run.exitCode === 0 && /No error has been found/.test(run.output)) verdict = "REJECTED";
  const result = { verdict, states: run.distinctStates, durationMs: run.durationMs, exitCode: run.exitCode };
  writeJson(join(dir, "verdict.json"), result);
  return result;
}

// -------------------------------------------------------------------- main --

async function main() {
  const binary = fxBin();
  const report = outDir("acp-compaction-run");
  writeJson(join(report, "manifest.json"), { binary, binary_sha256: sha256File(binary), toolchain: tlcToolchain(), bun: Bun.version });

  const results: object[] = [];
  let failed = false;
  for (const scenario of SCENARIOS) {
    const dir = join(report, "traces", scenario.name);
    const started = performance.now();
    const run = await runScenario(scenario, binary, dir);
    const checked = run.error ? null : await validate(run.events, scenario.compaction, scenario.notices, dir);
    const problems = [...run.problems];
    if (run.error) problems.push(run.error);
    if (checked && checked.verdict !== "ACCEPTED") problems.push(`TLC ${checked.verdict}`);
    if (run.stderr.trim() !== "") problems.push(`stderr: ${run.stderr.trim().slice(0, 300)}`);
    if (run.exits.some((code) => code !== 0)) problems.push(`exit codes ${run.exits.join(",")}`);
    const ms = Math.round(performance.now() - started);
    results.push({ name: scenario.name, verdict: checked?.verdict ?? "RUN_ERROR", states: checked?.states ?? null, events: run.events.length, liveRawIds: run.liveRawIds, ms, problems });
    if (problems.length > 0) failed = true;
    console.log(`${scenario.name}: ${problems.length === 0 ? "ok" : "FAIL"} (${run.events.length} events, ${ms} ms)${problems.length ? `\n  ${problems.join("\n  ")}` : ""}`);
  }

  // Controls: the trace bridge must accept conforming runs and reject bugs.
  const assistant = (same = false): TraceEvent => ({ kind: "assistant", same });
  const cu = (num: number, epoch: number, status: string): TraceEvent => ({ kind: "compaction_update", id: [num, epoch], status });
  const notice = (): TraceEvent => ({ kind: "notice" });
  const doneMsg = (same = false): TraceEvent => ({ kind: "message", same });
  const resume = (): TraceEvent => ({ kind: "resume" });
  const reload = (ids: number[]): TraceEvent => ({ kind: "reload", ids });
  const controls: Array<{ name: string; expect: Verdict; compaction: boolean; notices: boolean; events: TraceEvent[] }> = [
    {
      name: "conforming-resume",
      expect: "ACCEPTED",
      compaction: true,
      notices: true,
      events: [assistant(), cu(1, 1, "in_progress"), cu(1, 1, "failed"), cu(2, 1, "in_progress"), cu(2, 1, "completed"), resume(), cu(1, 2, "in_progress"), cu(1, 2, "completed"), reload([1, 2])],
    },
    {
      name: "compaction-gets-done-notice",
      expect: "REJECTED",
      compaction: true,
      notices: true,
      events: [cu(1, 1, "in_progress"), cu(1, 1, "completed"), notice()],
    },
    {
      name: "plain-gets-compaction-update",
      expect: "REJECTED",
      compaction: false,
      notices: false,
      events: [cu(1, 1, "in_progress"), cu(1, 1, "completed")],
    },
    {
      name: "plain-gets-notice",
      expect: "REJECTED",
      compaction: false,
      notices: false,
      events: [assistant(), notice(), assistant()],
    },
    {
      name: "resume-reuses-id",
      expect: "REJECTED",
      compaction: true,
      notices: false,
      events: [cu(1, 1, "in_progress"), cu(1, 1, "failed"), cu(2, 1, "in_progress"), cu(2, 1, "completed"), resume(), cu(1, 1, "in_progress"), cu(1, 1, "completed")],
    },
    {
      name: "missing-terminal-update",
      expect: "REJECTED",
      compaction: true,
      notices: false,
      events: [cu(1, 1, "in_progress"), reload([])],
    },
    {
      name: "reply-joins-across-done",
      expect: "REJECTED",
      compaction: false,
      notices: false,
      events: [assistant(false), doneMsg(false), assistant(true)],
    },
    {
      name: "replay-without-cap",
      expect: "REJECTED",
      compaction: false,
      notices: true,
      events: [notice(), reload([1])],
    },
    {
      name: "replay-missing-saved",
      expect: "REJECTED",
      compaction: true,
      notices: false,
      events: [cu(1, 1, "in_progress"), cu(1, 1, "completed"), reload([])],
    },
    {
      name: "empty",
      expect: "TOOL_ERROR",
      compaction: true,
      notices: false,
      events: [],
    },
  ];
  for (const control of controls) {
    const got = (await validate(control.events, control.compaction, control.notices, join(report, "controls", control.name))).verdict;
    const ok = got === control.expect;
    if (!ok) failed = true;
    console.log(`control ${control.name}: ${got} (expected ${control.expect})${ok ? "" : " FAIL"}`);
  }
  writeJson(join(report, "summary.json"), { results });
  console.log(`report: ${report}`);
  process.exit(failed ? 1 : 0);
}

if (import.meta.main) await main();
