import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { closeSync, constants as fsConstants, existsSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, rmSync, writeFileSync, writeSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { traceReportNames, waitForNewTraceReport } from "./trace-report";
import { endedLogLines, logLines, onlySessionId, parseCompleteJsonlLines, savedSession, savedSessionIds, savedText, savedToolCallIds, sessionDir } from "./saved-sessions";
import { bearer, rotateFxLogin, startFakeIssuer, writeFxLogin } from "./fx-login-fakes";
import { createHeldSseStream, sseData } from "./fixtures/tool-stream-parity";
import { tapeHoldsText } from "./tape-writes";

// The shared tmux helper imports eval helpers; do not load repository dotenv files.
process.env.FX_E2E_DISABLE_DOTENV = "1";
const {
  FAKE_GATEWAY_MODEL, TmuxSession, fakeGatewayFinalText, fakeGatewaySse, fakeGatewayToolCall,
  fakeShellRun, heldFakeGatewayFinalText, shellQuote, startDynamicFakeGateway,
  hasEmptyComposer, nonRepeatingText, tmuxAvailable,
  turnSettled,
} = await import("./tmux-helpers");
const { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, HAS_API_KEY } = await import("../evals/eval-helpers");
const { bunSpawnFx } = await import("./fx-spawn");

const HEAD = "HISTORY_HEAD_29b7";
const TAIL = "HISTORY_TAIL_16d3";
function heldReadFileCall(id: string, path: string) {
  const stream = createHeldSseStream();
  stream.sendRaw(sseData({
    type: "tool-call",
    toolCallId: id,
    toolName: "read_file",
    input: { path },
  }));
  return {
    response: stream.response,
    finish() {
      stream.sendRaw(sseData({
        type: "finish",
        finishReason: { unified: "tool-calls", raw: "tool-calls" },
      }) + sseData("[DONE]"));
      stream.close();
    },
    close() {
      stream.close();
    },
  };
}

// A fact entry, which the compacted conversation keeps whatever the turn
// numbers.
const HANDOFF = `Facts:\nF1: INTERNAL_HANDOFF_4e12: preserve ${HEAD} and ${TAIL}; follow the latest user request.`;
const FOLLOWUP = "FOLLOWUP_OK_732c";
const REOPEN = "REOPEN_OK_492a";
const ACTIVITY = /Compacting \d+% \((?:\d+h)?(?:\d+m)?\d+s\)/;
// The share of the summary written, then the compaction row's own clock.
const COMPACTION_CLOCK = /Compacting (\d+)% \(((?:\d+h)?(?:\d+m)?\d+s)\)/;
const TURN_CLOCK = /Working \(((?:\d+h)?(?:\d+m)?\d+s)\)/;
function clockSeconds(clock: string): number {
  const [, hours, minutes, seconds] = /^(?:(\d+)h)?(?:(\d+)m)?(\d+)s$/.exec(clock)!;
  return Number(hours ?? 0) * 3600 + Number(minutes ?? 0) * 60 + Number(seconds);
}
// The summary line a finished turn leaves after it, such as `  12s (↑34 ↓433)`.
const TURN_SUMMARY_LINE = /^  (\d+s|\d+m \d+s|\d+h \d{2}m)(?: \(↑[^\n]*\))?$/m;
/// The seconds on the summary line of the turn whose prompt holds `prompt`,
/// or null before that turn has finished.
function turnSummarySeconds(pane: string, prompt: string): number | null {
  const at = pane.lastIndexOf(prompt);
  if (at < 0) return null;
  const line = TURN_SUMMARY_LINE.exec(pane.slice(at));
  if (!line) return null;
  const [, hours, minutes, seconds] = /^(?:(\d+)h)?(?: ?(\d+)m)?(?: ?(\d+)s)?$/.exec(line[1]!)!;
  return Number(hours ?? 0) * 3600 + Number(minutes ?? 0) * 60 + Number(seconds ?? 0);
}
const COMPACTION_OUTPUT = /Compacting|compaction|Context compacted|No context to compact|Synthetic summary rejection|INTERNAL_HANDOFF_4e12/i;
// The line a successful compaction leaves in the transcript, with the time
// its row showed last.
const COMPACTED_LINE = /Context compacted \(((?:\d+h)?(?:\d+m)?\d+s)\)/g;
function compactedSeconds(text: string): number[] {
  return [...text.matchAll(COMPACTED_LINE)].map((match) => clockSeconds(match[1]!));
}
function withoutCompactedLines(text: string): string {
  return text.replace(COMPACTED_LINE, "");
}
// Ctrl+O gives each compaction's model call its own line, as for every call;
// nothing else there may speak of compaction.
const COMPACTION_CALL_LINE = /^  (?:[A-Z][a-z]{2} \d{1,2} )?\d{2}:\d{2}:\d{2} · [^\n]* \(compaction\)$/gm;
function withoutCompactionCallLines(full: string): string {
  return full.replace(COMPACTION_CALL_LINE, "");
}
// A manual compaction on an OpenAI or Anthropic model, as this one is, first
// notes in the transcript that their saved thinking can drop. It stays there
// by design; nothing else may speak of compaction. It wraps at any width.
const THINKING_NOTE = new RegExp(
  `Compaction can drop the saved thinking of ${FAKE_GATEWAY_MODEL}, so the next reply may miss some context. Press esc to cancel.`
    .split(" ").map((word) => word.replace(/[.*+?^${}()|[\]\\/]/g, "\\$&")).join("(?:\\s|\\x1b\\[[0-9;]*m)+"),
  "g",
);
function withoutThinkingNote(text: string): string {
  return text.replace(THINKING_NOTE, "");
}
function thinkingNotes(text: string): number {
  return text.match(THINKING_NOTE)?.length ?? 0;
}

type Trigger = "manual" | "auto" | "overflow" | "ordinary";
type Outcome = "success" | "cancel" | "empty" | "provider-error";

/// A session log's conversation: what a close or a reopen leaves as it was,
/// since the store adds only its own `closed` and `snapshot` lines then.
function conversationLines(text: string) {
  return parseCompleteJsonlLines<{ kind?: string }>(text).filter((line) => !["closed", "snapshot"].includes(line.kind ?? ""));
}

/// The compactions a session log holds.
function checkpoints(bytes: Buffer): number {
  return parseCompleteJsonlLines<{ kind?: string }>(bytes.toString()).filter((line) => line.kind === "compacted").length;
}

test("checkpoints ignores a half-written last JSONL line", () => {
  expect(checkpoints(Buffer.from('{"kind":"compacted"}\n{"kind":"turn","text":"half'))).toBe(1);
  expect(checkpoints(Buffer.from('{"kind":"turn","text":"half'))).toBe(0);
  expect(checkpoints(Buffer.from('{"kind":"compacted"}\n{"kind":"compacted"}\n'))).toBe(2);
  expect(checkpoints(Buffer.from(""))).toBe(0);
});

async function until(predicate: () => boolean, label: string, timeout = 20_000) {
  const deadline = Date.now() + timeout;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error(`timed out waiting for ${label}`);
    await Bun.sleep(20);
  }
}

/// `heldSummary` is the summary request of the attempt that waits for `summaryHold`.
async function fixture(trigger: Trigger, outcome: Outcome = "success", longResume = false, overflowDelayMs = 0, heldSummary = 1) {
  // Ctrl+O includes the recording path; keep it free of forbidden notice words.
  const root = mkdtempSync(join(tmpdir(), "fx-activity-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
    model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
  }));
  // Failure attempts need an older exchange outside the retained suffix, but
  // must leave the next ordinary request below the automatic pressure threshold.
  // A manual compaction of the one seed turn, a read and a reply, needs that
  // turn past the room the kept turns get (about half the point where
  // compaction is due), or it stays whole and there is nothing to compact.
  const seedTurns = trigger === "manual" && outcome !== "success" ? 3 : 1;
  const lines = seedTurns > 1 ? 400 : trigger === "ordinary" ? 2 : trigger === "auto" || longResume ? 18_000 : trigger === "manual" ? 4_800 : 1600;
  const seedLine = "history alpha beta gamma delta sample line\n";
  const seedReply = (turn: number) => `${turn === 1 ? HEAD : `HISTORY_MIDDLE_${turn}`}\n${nonRepeatingText(seedLine.length * lines, turn * 1000, seedLine)}SEED_DONE_${turn}${turn === seedTurns ? `\n${TAIL}` : ""}`;
  const summaryHold = heldFakeGatewayFinalText();
  const ordinaryHold = heldFakeGatewayFinalText();
  let phase: "seed" | "attempt" | "followup" | "reopen" = "seed";
  let summaries = 0;
  let ordinary = 0;
  let overflowSent = false;
  let terminal: InstanceType<typeof TmuxSession> | undefined;
  const requests: object[] = [];
  const gateway = startDynamicFakeGateway((raw) => {
    const request = JSON.parse(raw);
    const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
    requests.push({ phase, summary, at: Date.now(), bytes: raw.length,
      head: raw.includes(HEAD), tail: raw.includes(TAIL), handoff: raw.includes("INTERNAL_HANDOFF_4e12"),
      followup: raw.includes("Follow the latest request.") || raw.includes("Recover with another request."),
      reopen: raw.includes("Continue after reopening.") || raw.includes("Check the reopened context."),
    });
    if (summary) {
      summaries++;
      if (phase === "attempt" && outcome === "provider-error") {
        return Response.json({ error: { message: "Synthetic summary rejection for Bearer abcdef0123456789xyz" } }, { status: 400 });
      }
      if (phase === "attempt" && summaries === heldSummary) return summaryHold.response;
      // Each chunk/retry needs a fresh Response, not a consumed held body.
      return fakeGatewayFinalText(phase === "attempt" && outcome === "empty" ? "" : HANDOFF);
    }
    // Each seed turn reads a note before replying, so compaction has work to
    // summarize. That extra request is not counted as ordinary.
    const seedRead = `seed-read-${ordinary + 1}`;
    if (phase === "seed" && !raw.includes(`"${seedRead}"`)) return fakeGatewayToolCall(seedRead, "read_file", { path: "seed-notes.txt" });
    ordinary++;
    // No usage: the resumed fx scales its size estimates by the last usage
    // the session saved, and 3 input tokens would hide the seed's size.
    if (phase === "seed") return fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: seedReply(ordinary) },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
    if (phase === "attempt") {
      if (trigger === "overflow" && !overflowSent) {
        overflowSent = true;
        const overflow = Response.json({ error: {
          type: "invalid_request_error", code: "context_length_exceeded",
          message: "This model's maximum context length is 128000 tokens. The request exceeds the context window.",
        } }, { status: 400 });
        return overflowDelayMs > 0 ? Bun.sleep(overflowDelayMs).then(() => overflow) : overflow;
      }
      return ordinaryHold.response;
    }
    return fakeGatewayFinalText(phase === "reopen" ? REOPEN : FOLLOWUP);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    TERM: "xterm-256color", AI_GATEWAY_API_KEY: "synthetic-compaction-key",
    FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1",
    FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let sessionId = "";
  let eventsPath = "";
  let initial = Buffer.alloc(0);
  let launchIndex = 0;
  const stderrPaths: string[] = [];
  const tapes: string[] = [];
  async function cli(args: string[], expectedStderr = "") {
    const child = bunSpawnFx(args, { cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const timer = setTimeout(() => child.kill(), 30_000);
    try {
      const [code, stdout, stderr] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()]);
      expect(code).toBe(0);
      expect(stderr).toBe(expectedStderr);
      return JSON.parse(stdout);
    } finally { clearTimeout(timer); }
  }
  async function launch(withoutCredential = false, withTraceLog = true) {
    const tape = join(root, `terminal-${++launchIndex}.fxtape`);
    const stderr = join(root, `terminal-${launchIndex}.stderr`);
    tapes.push(tape);
    stderrPaths.push(stderr);
    const terminalEnv: Record<string, string> = { ...env, FX_RECORD: tape, FX_DEBUG_RECORD_SILENT_BANNER: "1",
      FX_TRACE_LOG: join(root, `terminal-${launchIndex}.trace`),
      FX_TRACE_SCOPES: "input,worker,session,scroll,agent,gateway,compaction",
    };
    if (withoutCredential) delete terminalEnv.AI_GATEWAY_API_KEY;
    if (!withTraceLog) {
      delete terminalEnv.FX_TRACE_LOG;
      delete terminalEnv.FX_TRACE_SCOPES;
    }
    // Do not inherit provider overrides, credentials, shell startup or dotenv state.
    const command = `/usr/bin/env -i ${Object.entries(terminalEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)} --resume ${shellQuote(sessionId)}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true,
      stderrPath: stderr, width: 90, height: 32, minimumHistoryLines: 25_000,
      startupWaitMs: 0,
    });
    // A composer can be painted while resume history is still being restored.
    // Wait for a stable frame, then acknowledge input without submitting a turn
    // or retiring the retained resume transcript before the tested /compact.
    await terminal.waitForStableComposer(20_000);
    await terminal.sendLiteral("startup-input-handshake");
    await terminal.waitForText("startup-input-handshake", 5000);
    await terminal.sendKeys("C-u");
    await terminal.waitForComposer(5000);
    return terminal;
  }
  async function waitForResumeHandoff() {
    if (lines < 18_000) return;
    const tracePath = join(root, `terminal-${launchIndex}.trace`);
    // Wait only after submission: the composer accepts input during restoration,
    // and the resumed flow's first frame commits before the reply can show.
    await until(() => readFileSync(tracePath, "utf8").includes("unwritten flow owed rows="),
      `resumed flow's first frame in ${tracePath}`, 60_000);
  }
  function durable() {
    const bytes = readFileSync(eventsPath);
    expect(bytes.subarray(0, initial.length).equals(initial)).toBe(true);
    return checkpoints(bytes);
  }
  async function close() {
    if (!terminal) return;
    expect(terminal.paneStatus()).toEqual({ dead: false, status: null });
    await terminal.sendText("/quit");
    expect(await terminal.waitForSessionEnd(5000)).toBe(true);
    await terminal.kill();
    terminal = undefined;
    for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
  }
  async function cleanup(passed: boolean) {
    if (!passed) {
      writeFileSync(join(root, "requests.json"), JSON.stringify({
        trigger, outcome, phase, seedTurns, summaries, ordinary, overflowSent, requests,
        paneStatus: terminal?.paneStatus(),
      }, null, 2));
      if (terminal) writeFileSync(join(root, "failure.scrollback.ansi"), await terminal.captureFullScrollbackEscapes());
      console.error(`compaction evidence retained: ${root}; phase=${phase}, summaries=${summaries}, ordinary=${ordinary}`);
    }
    summaryHold.dispose();
    ordinaryHold.dispose();
    await terminal?.kill();
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
  }
  try {
    for (let turn = 1; turn <= seedTurns; turn++) {
      const reply = await cli(["ask", "--json", "--auto", ...(sessionId ? ["--resume", sessionId] : []), `Seed ordinary historical turn ${turn}.`], "Reading seed-notes.txt\n");
      if (sessionId) expect(reply.session_id).toBe(sessionId);
      else sessionId = reply.session_id;
      expect(sessionId).toBeTruthy();
      expect(ordinary).toBe(turn);
      expect(summaries).toBe(0);
    }
    eventsPath = join(sessionDir(home, sessionId), "log.jsonl");
    initial = readFileSync(eventsPath);
    // A large read's body is one of the session's blobs (D44).
    expect(savedText(home, sessionId)).toContain(HEAD);
    expect(savedText(home, sessionId)).toContain(TAIL);
    expect(checkpoints(initial)).toBe(0);
    expect(summaries).toBe(0);
    expect(ordinary).toBe(seedTurns);
    phase = "attempt";
    return {
      launch, close, cleanup, durable, cli, tapes, root, seedTurns, summaryHold, ordinaryHold, waitForResumeHandoff,
      savedEvents: () => readFileSync(eventsPath, "utf8"),
      counts: () => ({ summaries, ordinary, overflowSent }),
      phase: (value: typeof phase) => { phase = value; },
      lastRequest: () => gateway.requests.at(-1)!.body,
      requestsContaining: (marker: string) => gateway.requests.map((request) => request.body).filter((body) => body.includes(marker)),
    };
  } catch (error) { await cleanup(false); throw error; }
}

/// Compaction leaves nothing in the transcript but one `Context compacted`
/// line for each compaction that succeeded on this screen.
async function assertCompactionQuiet(terminal: InstanceType<typeof TmuxSession>, root: string, label: string, compacted = 0, notes = 0) {
  const inline = await terminal.captureFullScrollbackEscapes();
  writeFileSync(join(root, `${label}.scrollback.ansi`), inline);
  expect(inline.length).toBeGreaterThan(0);
  expect(compactedSeconds(inline)).toHaveLength(compacted);
  expect(thinkingNotes(inline)).toBe(notes);
  expect(withoutThinkingNote(withoutCompactedLines(inline))).not.toMatch(COMPACTION_OUTPUT);
  await terminal.sendKeys("C-o");
  await terminal.waitForText("esc close · pgup/pgdn scroll", 5000);
  await terminal.sendKeys("End");
  const full = await terminal.waitForPane((pane) => pane.includes("esc close · pgup/pgdn scroll"), 5000);
  writeFileSync(join(root, `${label}.full-transcript.txt`), full);
  // The full transcript shows one page, which may not reach the line.
  expect(compactedSeconds(full).length).toBeLessThanOrEqual(compacted);
  expect(withoutThinkingNote(withoutCompactedLines(withoutCompactionCallLines(full)))).not.toMatch(COMPACTION_OUTPUT);
  await terminal.sendKeys("C-o");
  await terminal.waitForComposer(5000);
}

async function assertLive(terminal: InstanceType<typeof TmuxSession>) {
  const first = await terminal.waitForText(ACTIVITY, 10_000);
  const clock = first.match(ACTIVITY)![0];
  const markers = new Set<boolean>();
  const later = await terminal.waitForPane((pane) => {
    const rows = pane.split("\n").filter((line) => ACTIVITY.test(line));
    if (rows.length === 0) return false;
    expect(rows).toHaveLength(1);
    expect(rows[0]).not.toMatch(/[↑↓]|tokens|chunk/i);
    markers.add(rows[0].includes("•"));
    return markers.size === 2 && !rows[0].includes(clock);
  }, 5000);
  expect(later.match(/Compacting/g)).toHaveLength(1);
}

/// One turn reads a.txt, b.txt and c.txt, and a compaction between the first
/// read and the second summarizes the first: `auto` before the next request,
/// `overflow` after the provider refuses it for its size. The session still
/// saves the first read (D87), so a reopened transcript and Ctrl+O show the
/// turn as it ran, while the model never gets a.txt back: not on the next
/// turn, and not after the reopen.
// fx measures a request as a whole, tool catalog included, and compacts when
// that estimate reaches 10% of the usable input: the window less the 8192
// tokens kept for output. The turn must compact once, after a.txt's preview
// and before the calls that follow. Measured: a point below about 6.6k
// compacts on the turn's first request, and a point up to about 8.9k gives
// exactly one compaction. The point, 7.8k, sits about 1.1k from either side,
// so a tool catalog that grows by less than that keeps one compaction.
const FOLDED_AUTO_COMPACT_AT_TOKENS = 7_800;
const FOLDED_AUTO_CONTEXT_WINDOW = FOLDED_AUTO_COMPACT_AT_TOKENS * 10 + 8192;

async function foldedReadAfterReopen(trigger: "auto" | "overflow") {
  const root = mkdtempSync(join(tmpdir(), `fx-folded-read-${trigger}-`));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  // One-letter words count as a token each, so a.txt's preview pushes the
  // turn's next request past 10% of the window, which the first stays under.
  const FOLDED = "FOLDED_READ_5c2e";
  const letters = "a b c d e f g h i j k l m n o p q r s t";
  writeFileSync(join(workspace, "a.txt"), `${FOLDED} ${letters}\n${`${letters}\n`.repeat(999)}`);
  writeFileSync(join(workspace, "b.txt"), "bravo\n");
  writeFileSync(join(workspace, "c.txt"), "charlie\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
    model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
    ...(trigger === "auto" ? { auto_compact_percent: 10 } : {}),
  }));
  const PROMPT = "Read the three files.";
  const DONE = "FOLDED_TURN_DONE_7c1a";
  const handoff = "Facts:\nF1: FOLDED_HANDOFF_51aa: the user asked to read three files.";
  let phase: "seed" | "turn" | "next" | "reopen" = "seed";
  let turnSteps = 0;
  const thirdRead = heldReadFileCall("read_c", "c.txt");
  const bodies: { phase: typeof phase; summary: boolean; body: string }[] = [];
  const gateway = startDynamicFakeGateway((raw) => {
    const request = JSON.parse(raw);
    // A summary request can keep the conversation's tools for the cache, so
    // its instruction marks it too.
    const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
      raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
    bodies.push({ phase, summary, body: raw });
    if (summary) return fakeGatewayFinalText(handoff);
    if (phase === "seed") {
      if (!raw.includes('"seed-read"')) return fakeGatewayToolCall("seed-read", "read_file", { path: "seed-notes.txt" });
      // No usage, which would scale fx's later size estimates.
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: `${"history alpha beta gamma delta sample line\n".repeat(40)}SEED_DONE` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    if (phase === "next") return fakeGatewayFinalText("NEXT_OK");
    if (phase === "reopen") return fakeGatewayFinalText(REOPEN);
    turnSteps++;
    const steps: Array<() => Response> = [
      () => fakeGatewayToolCall("read_a", "read_file", { path: "a.txt", line_count: 1000 }),
      ...(trigger === "overflow" ? [() => Response.json({ error: {
        type: "invalid_request_error", code: "context_length_exceeded",
        message: "This model's maximum context length is 128000 tokens. The request exceeds the context window.",
      } }, { status: 400 })] : []),
      () => fakeGatewayToolCall("read_b", "read_file", { path: "b.txt" }),
      () => thirdRead.response,
    ];
    return steps[turnSteps - 1]?.() ?? fakeGatewayFinalText(DONE);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: FOLDED_AUTO_CONTEXT_WINDOW, max_tokens: 8192 }] });
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    TERM: "xterm-256color", AI_GATEWAY_API_KEY: "synthetic-compaction-key",
    FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1",
    FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let terminal: InstanceType<typeof TmuxSession> | undefined;
  const stderrPaths: string[] = [];
  async function launch(resume: string | null) {
    const stderrPath = join(root, `terminal-${stderrPaths.length + 1}.stderr`);
    stderrPaths.push(stderrPath);
    const command = `/usr/bin/env -i ${Object.entries(env).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)}${resume ? ` --resume ${shellQuote(resume)}` : ""}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true,
      stderrPath, width: 100, height: 40, startupWaitMs: 0,
    });
    await terminal.waitForStableComposer(20_000);
    return terminal;
  }
  async function quit() {
    await terminal!.sendText("/quit");
    expect(await terminal!.waitForSessionEnd(10_000)).toBe(true);
    await terminal!.kill();
    terminal = undefined;
  }
  const finished = (pane: string, marker: string) => pane.includes(marker) && hasEmptyComposer(pane) && turnSettled(pane);
  const turnRows = (pane: string) => pane.slice(pane.lastIndexOf(`┃ ${PROMPT}`));
  let passed = false;
  try {
    const live = await launch(null);
    await live.sendText("Seed one turn.");
    await live.waitForPane((pane) => finished(pane, "SEED_DONE") && /^  (?:[^\n]* · )?\d+s(?: \(↑[^\n]*\))?$/m.test(pane), 20_000);
    phase = "turn";
    await live.sendText(PROMPT);
    await live.waitForText("Preparing to read c.txt · 1 completed", 30_000);
    thirdRead.finish();
    const liveRows = turnRows(await live.waitForPane((pane) => finished(pane, DONE) && /Explored \d files/.test(pane), 30_000));
    expect(bodies.some((entry) => entry.phase === "turn" && entry.summary)).toBe(true);
    // Live, the compaction's row splits the reads in two, and both
    // post-compaction reads share one compact row just like on resume.
    // fx saves no compaction row, so after reopen all three reads share one.
    const liveAt = (row: string) => liveRows.indexOf(row);
    const livePostCompactionReads = "● Read b.txt, c.txt";
    expect(liveAt("● Read a.txt L1-1000")).toBeGreaterThanOrEqual(0);
    expect(liveAt("✓ Context compacted (")).toBeGreaterThan(liveAt("● Read a.txt L1-1000"));
    expect(liveAt(livePostCompactionReads)).toBeGreaterThan(liveAt("✓ Context compacted ("));
    expect(liveRows).not.toContain("Preparing to read");
    expect(liveRows).not.toContain("Pending read");
    expect(liveRows).toContain("Explored 3 files");
    phase = "next";
    await live.sendText("Next live turn.");
    await live.waitForPane((pane) => finished(pane, "NEXT_OK"), 20_000);
    await quit();

    const id = onlySessionId(home);
    const reopened = await launch(id);
    const reopenedRows = turnRows(await reopened.waitForPane((pane) => pane.includes(DONE) && hasEmptyComposer(pane), 20_000));
    expect(reopenedRows).toContain("● Read a.txt, b.txt, c.txt");
    expect(reopenedRows).toContain("Explored 3 files");
    // Ctrl+O shows a.txt's read too, pages above its end.
    await reopened.sendKeys("C-o");
    let page = await reopened.waitForText("esc close · pgup/pgdn scroll", 5000);
    const pages = [page];
    while (!page.includes(`┃ ${PROMPT}`) && pages.length < 40) {
      await reopened.sendKeys("PageUp");
      const before = page;
      page = await reopened.waitForPane((pane) => pane !== before, 5000);
      pages.push(page);
    }
    const full = pages.join("\n");
    expect(full).toContain("● Read a.txt");
    expect(full).toContain("● Read b.txt");
    expect(full).toContain("● Read c.txt");
    expect(full).toContain(FOLDED);
    await reopened.sendKeys("Escape");
    await reopened.waitForComposer(5000);
    phase = "reopen";
    await reopened.sendText("Continue after reopening.");
    await reopened.waitForPane((pane) => finished(pane, REOPEN), 20_000);
    await quit();
    // The log holds the turn once, whole, as `fx session` shows it.
    logLines(home, id);
    expect(savedToolCallIds((await savedSession(home, id)).history)).toEqual(["seed-read", "read_a", "read_b", "read_c"]);

    // The summary stands in for a.txt in every request after the compaction.
    const after = bodies.filter((entry) => entry.phase === "next" || entry.phase === "reopen");
    expect(after.length).toBeGreaterThanOrEqual(2);
    for (const entry of after) expect(entry.body.includes(FOLDED)).toBe(false);
    for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
    passed = true;
  } finally {
    if (!passed) {
      if (terminal) writeFileSync(join(root, "failure.pane.txt"), await terminal.capturePane());
      console.error(`folded read evidence retained: ${root}; phase=${phase}`);
    }
    thirdRead.close();
    await terminal?.kill();
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
  }
}

describe.skipIf(!tmuxAvailable())("tui: compaction activity", () => {
  for (const trigger of ["manual", "auto", "overflow"] as const) {
    test(`${trigger}: held summary is transient, commits once released, and resumes ordinary work`, async () => {
      const f = await fixture(trigger, "success", trigger === "manual");
      let passed = false;
      try {
        const terminal = await f.launch();
        // First interaction after a long resume; do not retire the resume source with a prompt.
        await terminal.sendText(trigger === "manual" ? "/compact" : "Continue the current turn.");
        await until(() => f.counts().summaries === 1, "first summary request");
        await assertLive(terminal);
        expect(f.durable()).toBe(0);
        expect(f.counts().ordinary).toBe(f.seedTurns + (trigger === "overflow" ? 1 : 0));
        if (trigger === "manual") {
          await terminal.sendKeys("C-o");
          await terminal.waitForText("esc close · pgup/pgdn scroll", 5000);
          expect(withoutThinkingNote(await terminal.capturePane())).not.toMatch(COMPACTION_OUTPUT);
          await terminal.sendKeys("C-o");
          await terminal.waitForText(ACTIVITY, 5000);
          await terminal.resizeWindow(52, 24);
          await terminal.waitForText(ACTIVITY, 5000);
          await terminal.resizeWindow(90, 32);
        }
        f.summaryHold.release(HANDOFF);
        await until(() => f.durable() > 0, "acknowledged checkpoint");
        if (trigger === "manual") {
          await terminal.waitForPane((pane) => !ACTIVITY.test(pane) && hasEmptyComposer(pane) && compactedSeconds(pane).length === 1, 10_000);
          expect(f.counts().ordinary).toBe(f.seedTurns);
          // The reply holds only facts, so fx asks once more for the notes
          // of the turn that did work.
          expect(f.counts().summaries).toBe(2);
        } else {
          await until(() => f.counts().ordinary === f.seedTurns + (trigger === "overflow" ? 2 : 1), "ordinary request after compaction");
          const pane = await terminal.waitForText(/Working \(/, 10_000);
          expect(pane).not.toMatch(ACTIVITY);
          expect(f.lastRequest()).toContain("INTERNAL_HANDOFF_4e12");
          f.ordinaryHold.release("CURRENT_TURN_OK_f713");
          await f.waitForResumeHandoff();
          await terminal.waitForPane((pane) => pane.includes("CURRENT_TURN_OK_f713") && hasEmptyComposer(pane) && turnSettled(pane), 10_000);
        }
        expect(f.counts().overflowSent).toBe(trigger === "overflow");
        expect(f.durable()).toBe(1);
        const before = f.counts();
        f.phase("followup");
        await terminal.sendText("Follow the latest request.");
        await terminal.waitForPane((pane) => pane.includes(FOLLOWUP) && hasEmptyComposer(pane) && turnSettled(pane), 10_000);
        expect(f.counts()).toEqual({ ...before, ordinary: before.ordinary + 1 });
        expect(f.lastRequest()).toContain("INTERNAL_HANDOFF_4e12");
        // Only the manual compaction notes the saved thinking first.
        await assertCompactionQuiet(terminal, f.root, "completed", 1, trigger === "manual" ? 1 : 0);
        await f.close();
        f.phase("reopen");
        const reopened = await f.launch();
        await reopened.sendText("Continue after reopening.");
        await f.waitForResumeHandoff();
        await reopened.waitForPane((pane) => pane.includes(REOPEN) && hasEmptyComposer(pane), 10_000);
        expect(f.counts()).toEqual({ ...before, ordinary: before.ordinary + 2 });
        expect(f.durable()).toBe(1);
        expect(f.lastRequest()).toContain("INTERNAL_HANDOFF_4e12");
        // The line is not saved, so the reopened session does not show it.
        await assertCompactionQuiet(reopened, f.root, "reopened");
        await f.close();
        for (const tape of f.tapes) {
          const replay = await f.cli(["replay", tape, "--json"]);
          expect(replay.frame_count).toBeGreaterThan(0);
          expect(replay.stdout_bytes).toBeGreaterThan(0);
        }
        passed = true;
      } finally { await f.cleanup(passed); }
    }, 120_000);
  }

  test("auto: Esc during the summary's follow-up saves the summary, keeps the prompt, and the message sent meanwhile does not compact again", async () => {
    const f = await fixture("auto", "success", false, 0, 2);
    let passed = false;
    try {
      const terminal = await f.launch();
      await terminal.sendText("Continue the current turn.");
      // The first notes hold only facts, so fx asks a follow-up; it is held.
      await until(() => f.counts().summaries === 2, "follow-up request in flight");
      await terminal.waitForText(ACTIVITY, 10_000);
      f.phase("followup");
      await terminal.sendText("Follow the latest request.");
      await terminal.sendInterruptEscapePair(10_000);
      await until(() => f.durable() === 1, "summary saved after the cancel");
      await terminal.waitForPane((pane) => pane.includes(FOLLOWUP) && hasEmptyComposer(pane) && turnSettled(pane), 20_000);
      // The next turn reads the saved summary and asks for none of its own.
      expect(f.counts().summaries).toBe(2);
      expect(f.lastRequest()).toContain("INTERNAL_HANDOFF_4e12");
      expect(f.savedEvents()).toContain("Continue the current turn.");
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 120_000);

  test("manual: the row moves while the model reads, then counts the summary as it is written", async () => {
    const f = await fixture("manual", "success");
    let passed = false;
    try {
      const terminal = await f.launch();
      await terminal.sendText("/compact");
      await until(() => f.counts().summaries === 1, "first summary request");
      const seen: number[] = [];
      const record = (pane: string) => {
        const rows = pane.split("\n").filter((line) => COMPACTION_CLOCK.test(line));
        if (rows.length === 0) return null;
        expect(rows).toHaveLength(1);
        const value = Number(COMPACTION_CLOCK.exec(rows[0]!)![1]);
        seen.push(value);
        return value;
      };
      // The reply is held, so nothing of the summary has arrived. The row
      // moves all the same: the request earns a share of the row for its wait.
      await terminal.waitForPane((pane) => (record(pane) ?? 0) >= 2, 15_000);
      const waited = seen.at(-1)!;
      // A wait earns less than half of the row.
      expect(waited).toBeLessThan(50);
      // Two of the five sections arrive; the rest is held. They are a third
      // of the notes, far more than a wait of this length can earn.
      f.summaryHold.send("Rules:\nnone\n\nDecisions:\nnone\n\n");
      const counted = await terminal.waitForPane((pane) => (record(pane) ?? 0) >= waited + 20, 10_000);
      const count = seen.at(-1)!;
      expect(count).toBeLessThan(100);
      // Once its notes arrive, only notes move the row: its clock runs on
      // for three seconds and the count holds.
      const since = clockSeconds(COMPACTION_CLOCK.exec(counted)![2]!);
      await terminal.waitForPane((pane) => {
        const row = COMPACTION_CLOCK.exec(pane);
        if (row === null) return false;
        expect(record(pane)).toBe(count);
        return clockSeconds(row[2]!) >= since + 3;
      }, 15_000);
      f.summaryHold.release(HANDOFF);
      await until(() => f.durable() > 0, "acknowledged checkpoint");
      await terminal.waitForPane((pane) => {
        record(pane);
        return !ACTIVITY.test(pane) && hasEmptyComposer(pane) && compactedSeconds(pane).length === 1;
      }, 10_000);
      // The percentage only goes up.
      for (let i = 1; i < seen.length; i++) expect(seen[i]!).toBeGreaterThanOrEqual(seen[i - 1]!);
      expect(seen.some((value) => value > 0 && value < 100)).toBe(true);
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 120_000);

  test("manual: a summary stream that breaks midway keeps its count while another model finishes", async () => {
    const f = await fixture("manual", "success");
    let passed = false;
    try {
      const terminal = await f.launch();
      await terminal.sendText("/compact");
      await until(() => f.counts().summaries === 1, "first summary request");
      const seen: number[] = [];
      const record = (pane: string) => {
        const row = COMPACTION_CLOCK.exec(pane);
        if (row) seen.push(Number(row[1]));
        return row ? Number(row[1]) : null;
      };
      // The row is up while the reply is held.
      await terminal.waitForPane((pane) => record(pane) !== null, 10_000);
      f.summaryHold.send("Rules:\nnone\n\nDecisions:\nnone\n\n");
      // The two sections are counted: a wait this short earns far less.
      await terminal.waitForPane((pane) => (record(pane) ?? 0) >= 20, 10_000);
      const before = seen.at(-1)!;
      // The stream ends before the reply is finished; fx asks another model.
      f.summaryHold.dispose();
      await until(() => f.counts().summaries >= 2, "a second summary request");
      await until(() => f.durable() > 0, "acknowledged checkpoint");
      await terminal.waitForPane((pane) => {
        record(pane);
        return !ACTIVITY.test(pane) && hasEmptyComposer(pane) && compactedSeconds(pane).length === 1;
      }, 10_000);
      for (let i = 1; i < seen.length; i++) expect(seen[i]!).toBeGreaterThanOrEqual(seen[i - 1]!);
      expect(Math.min(...seen.slice(seen.indexOf(before)))).toBeGreaterThanOrEqual(before);
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 120_000);

  test("overflow: compaction counts its own time from zero with its count, and the turn clock goes on from where it stopped", async () => {
    // The turn's first request answers with the overflow only after 3 s, so
    // the turn clock is past zero when compaction starts.
    const f = await fixture("overflow", "success", false, 3000);
    let passed = false;
    try {
      const terminal = await f.launch();
      await terminal.sendText("Continue the current turn.");
      let before = -1;
      const started = await terminal.waitForPane((pane) => {
        const turn = TURN_CLOCK.exec(pane);
        if (turn) before = Math.max(before, clockSeconds(turn[1]!));
        return COMPACTION_CLOCK.test(pane);
      }, 15_000);
      expect(before).toBeGreaterThanOrEqual(2);
      expect(clockSeconds(COMPACTION_CLOCK.exec(started)![2]!)).toBeLessThanOrEqual(1);
      // The summary is held, so the row's count stays below 100% while its
      // own clock runs well past what the turn showed.
      let most = 0;
      await terminal.waitForPane((pane) => {
        const row = COMPACTION_CLOCK.exec(pane);
        if (row) most = Math.max(most, clockSeconds(row[2]!));
        return row !== null && Number(row[1]) < 100 && clockSeconds(row[2]!) >= 6;
      }, 15_000);
      f.summaryHold.release(HANDOFF);
      await until(() => f.durable() > 0, "acknowledged checkpoint");
      const resumed = await terminal.waitForText(TURN_CLOCK, 10_000);
      expect(resumed).not.toMatch(COMPACTION_CLOCK);
      // The turn goes on from the second compaction started in, plus at most
      // the second the release took; the 6 s or more of compaction are not in it.
      const after = clockSeconds(TURN_CLOCK.exec(resumed)![1]!);
      expect(after).toBeGreaterThanOrEqual(before);
      expect(after).toBeLessThanOrEqual(before + 2);
      f.ordinaryHold.release("CURRENT_TURN_OK_f713");
      const finished = await terminal.waitForPane((pane) =>
        pane.includes("CURRENT_TURN_OK_f713") && hasEmptyComposer(pane) && turnSummarySeconds(pane, "Continue the current turn.") !== null, 10_000);
      // The finished turn's duration leaves out the compaction too: about
      // what its clock showed, not that plus the 6 s of compaction.
      const total = turnSummarySeconds(finished, "Continue the current turn.")!;
      expect(total).toBeGreaterThanOrEqual(after - 1);
      expect(total).toBeLessThanOrEqual(after + 2);
      // The compaction leaves one line with the time its row showed last,
      // plus at most the moments the release and the save took.
      expect(finished).toContain("✓ Context compacted (");
      const lines = compactedSeconds(finished);
      expect(lines).toHaveLength(1);
      expect(lines[0]).toBeGreaterThanOrEqual(most);
      expect(lines[0]).toBeLessThanOrEqual(most + 2);
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 90_000);

  for (const trigger of ["manual", "auto"] as const) {
    test(`${trigger}: a message submitted during a held compaction waits and runs after with compacted context`, async () => {
      const f = await fixture(trigger, "success", trigger === "manual");
      let passed = false;
      try {
        const terminal = await f.launch();
        await terminal.sendText(trigger === "manual" ? "/compact" : "Continue the current turn.");
        await until(() => f.counts().summaries === 1, "summary request in flight");
        await terminal.waitForText(ACTIVITY, 10_000);
        const steer = trigger === "manual" ? "STEER_DURING_COMPACT_7f2a" : "STEER_DURING_AUTOCOMPACT_3b9c";
        await terminal.sendText(steer);
        // While the summary is held, the message must neither start its own
        // turn nor cancel the compaction: no new gateway request arrives and
        // the activity row stays visible. The resume backlog can delay fresh
        // transcript cards, so only footer activity is asserted here.
        await Bun.sleep(1500);
        expect(f.counts()).toEqual({ summaries: 1, ordinary: f.seedTurns, overflowSent: false });
        await terminal.waitForText(ACTIVITY, 5000);
        // Flip phases before releasing so every later ordinary request gets a
        // fresh FOLLOWUP response; the steer turn can start within milliseconds
        // of the checkpoint, before a later flip would land.
        f.phase("followup");
        f.summaryHold.release(HANDOFF);
        await until(() => f.durable() > 0, "acknowledged checkpoint");
        await f.waitForResumeHandoff();
        await until(() => f.requestsContaining(steer).length > 0, "steer request after compaction");
        expect(f.requestsContaining(steer)[0]).toContain("INTERNAL_HANDOFF_4e12");
        await terminal.waitForPane((pane) => pane.includes(FOLLOWUP) && hasEmptyComposer(pane), 20_000);
        await f.close();
        passed = true;
      } finally { await f.cleanup(passed); }
    }, 90_000);
  }

  test("overflow: a message submitted during held in-turn compaction rides the rebuilt request", async () => {
    const f = await fixture("overflow", "success");
    let passed = false;
    try {
      const terminal = await f.launch();
      await terminal.sendText("Continue the current turn.");
      await until(() => f.counts().summaries === 1, "summary request in flight");
      await terminal.waitForText(ACTIVITY, 10_000);
      const steer = "STEER_DURING_OVERFLOW_5c1d";
      await terminal.sendText(steer);
      // While the summary is held, the message must neither start its own
      // turn nor cancel the compaction.
      await Bun.sleep(1500);
      expect(f.counts()).toEqual({ summaries: 1, ordinary: f.seedTurns + 1, overflowSent: true });
      await terminal.waitForText(ACTIVITY, 5000);
      f.summaryHold.release(HANDOFF);
      await until(() => f.durable() > 0, "acknowledged checkpoint");
      // The rebuilt continuation is held by ordinaryHold; the steering must
      // already ride it, as same-turn guidance, before any reply arrives.
      await until(() => f.requestsContaining(steer).length > 0, "steering in the rebuilt request");
      const steered = f.requestsContaining(steer);
      expect(steered).toHaveLength(1);
      expect(steered[0]).toContain("<user_steering>");
      expect(steered[0]).toContain("INTERNAL_HANDOFF_4e12");
      f.ordinaryHold.release("CURRENT_TURN_OK_OVERFLOW_STEER");
      await terminal.waitForPane((pane) => pane.includes("CURRENT_TURN_OK_OVERFLOW_STEER") && hasEmptyComposer(pane) && turnSettled(pane), 20_000);
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 90_000);

  for (const outcome of ["cancel", "empty", "provider-error"] as const) {
    test(`manual ${outcome}: scoped feedback preserves history and permits later input and reopen`, async () => {
      const f = await fixture("manual", outcome);
      let passed = false;
      try {
        const terminal = await f.launch();
        await terminal.sendText("/compact");
        await until(() => f.counts().summaries > 0, "summary boundary");
        if (outcome !== "provider-error") {
          await assertLive(terminal);
          // The note is up while the summary runs, so Esc can still cancel it.
          await terminal.waitForPane((pane) => thinkingNotes(pane) === 1 && ACTIVITY.test(pane), 5000);
          expect(f.durable()).toBe(0);
          if (outcome === "cancel") {
            await terminal.sendInterruptEscapePair(10_000);
          } else f.summaryHold.release("");
        }
        const feedback = outcome === "cancel"
          ? "Compaction cancelled. Try /compact again when ready."
          : "Compaction failed. Try /compact again.";
        await terminal.waitForPane((pane) => !ACTIVITY.test(pane) && pane.includes(feedback) && hasEmptyComposer(pane), 15_000);
        expect(f.durable()).toBe(0);
        expect(f.counts().ordinary).toBe(f.seedTurns);
        // A failed or empty summary is retried once on the fallback model.
        expect(f.counts().summaries).toBe(outcome === "cancel" ? 1 : 2);
        const afterFailure = f.counts();
        if (outcome === "cancel") f.summaryHold.dispose();
        await terminal.sendKeys("Escape");
        await terminal.waitForPane((pane) => !/compact/i.test(withoutThinkingNote(pane)) && hasEmptyComposer(pane), 5000);
        await assertCompactionQuiet(terminal, f.root, "failed", 0, 1);
        f.phase("followup");
        await terminal.sendText("Recover with another request.");
        await terminal.waitForPane((pane) => pane.includes(FOLLOWUP) && hasEmptyComposer(pane) && turnSettled(pane), 10_000);
        expect(f.counts()).toEqual({ ...afterFailure, ordinary: f.seedTurns + 1 });
        expect(f.lastRequest()).toContain(HEAD);
        expect(f.lastRequest()).toContain(TAIL);
        expect(f.lastRequest()).not.toContain("INTERNAL_HANDOFF_4e12");
        expect(f.durable()).toBe(0);
        await f.close();
        f.phase("reopen");
        const reopened = await f.launch();
        await reopened.sendText("Check the reopened context.");
        await reopened.waitForPane((pane) => pane.includes(REOPEN) && hasEmptyComposer(pane), 10_000);
        expect(f.counts()).toEqual({ ...afterFailure, ordinary: f.seedTurns + 2 });
        expect(f.lastRequest()).toContain(HEAD);
        expect(f.lastRequest()).toContain(TAIL);
        expect(f.lastRequest()).not.toContain("INTERNAL_HANDOFF_4e12");
        expect(f.durable()).toBe(0);
        await assertCompactionQuiet(reopened, f.root, "failed-reopen");
        await f.close();
        passed = true;
      } finally { await f.cleanup(passed); }
    }, 90_000);
  }

  for (const trigger of ["auto", "ordinary"] as const) {
    test(`${trigger}: cancellation provenance preserves the correct transcript after reopen`, async () => {
      const f = await fixture(trigger);
      let passed = false;
      try {
        const terminal = await f.launch();
        await terminal.sendText("Cancel this held response.");
        await until(() => trigger === "auto" ? f.counts().summaries === 1 : f.counts().ordinary === 2, "held cancellation boundary");
        await terminal.waitForText(trigger === "auto" ? ACTIVITY : /Working \(/, 10_000);
        await terminal.sendInterruptEscapePair(10_000);
        if (trigger === "auto") {
          await terminal.waitForText("Compaction cancelled.", 10_000);
          // An empty composer already exists while feedback is visible. Wait
          // for Escape's visible acknowledgement, not a fixed sendKeys delay,
          // so the slash in /quit cannot become part of a Meta key sequence.
          terminal.sendKeysImmediate(["Escape"]);
        } else {
          await terminal.waitForText("Cancelled", 10_000);
        }
        await terminal.waitForPane((pane) => hasEmptyComposer(pane) &&
          !/Compaction cancelled|Compacting|Working|Thinking/.test(pane), 5000);
        const interruptions = () => parseCompleteJsonlLines<{ kind?: string; type?: string; data: { reason?: string; cancellation_origin?: string } }>(f.savedEvents())
          .filter((line) => line.kind === "item" && line.type === "interruption");
        await until(() => interruptions().length === 1, "durable cancellation", 5000);
        expect(interruptions()[0].data.reason).toBe("cancelled");
        // An ordinary cancellation leaves its origin out, which reads as "turn".
        expect((interruptions()[0].data.cancellation_origin ?? "turn") === "compaction").toBe(trigger === "auto");
        const cancelledCounts = { summaries: trigger === "auto" ? 1 : 0,
          ordinary: f.seedTurns + (trigger === "ordinary" ? 1 : 0), overflowSent: false };
        expect(f.counts()).toEqual(cancelledCounts);
        expect(f.durable()).toBe(0);
        const cancelledEvents = f.savedEvents();
        await f.close();
        expect(f.counts()).toEqual(cancelledCounts);
        expect(f.savedEvents().startsWith(cancelledEvents)).toBe(true);
        expect(conversationLines(f.savedEvents())).toEqual(conversationLines(cancelledEvents));

        const reopened = await f.launch();
        await reopened.sendKeys("C-o");
        await reopened.waitForText("esc close · pgup/pgdn scroll", 5000);
        await reopened.sendKeys("End");
        const full = await reopened.waitForPane((pane) => pane.includes("Cancel this held response."), 5000);
        writeFileSync(join(f.root, "cancellation-reopened.txt"), full);
        expect(full.includes("Cancelled")).toBe(trigger === "ordinary");
        expect(withoutCompactionCallLines(full)).not.toMatch(COMPACTION_OUTPUT);
        await reopened.sendKeys("C-o");
        await reopened.waitForComposer(5000);
        expect(await reopened.captureFullScrollbackEscapes()).not.toMatch(COMPACTION_OUTPUT);
        // Typing /quit while the resumed history is still being written grows
        // the footer, so fx writes the rest at once, and the quit waits until
        // the terminal takes it. That can outlast close's wait on a slow runner.
        await f.waitForResumeHandoff();
        await f.close();
        expect(f.counts()).toEqual(cancelledCounts);
        expect(f.savedEvents().startsWith(cancelledEvents)).toBe(true);
        expect(conversationLines(f.savedEvents())).toEqual(conversationLines(cancelledEvents));
        expect(f.durable()).toBe(0);
        for (const tape of f.tapes) {
          const replay = await f.cli(["replay", tape, "--json"]);
          expect(replay.frame_count).toBeGreaterThan(0);
          expect(replay.stdout_bytes).toBeGreaterThan(0);
        }
        passed = true;
      } finally { await f.cleanup(passed); }
    }, 60_000);
  }

  for (const trigger of ["auto", "overflow"] as const) {
    test(`${trigger}: a read the compaction inside its turn summarized still shows after reopen, and the model never gets it back`, async () => {
      await foldedReadAfterReopen(trigger);
    }, 120_000);
  }

  test("manual failure then success: /trace records compaction decisions and failures without FX_TRACE", async () => {
    const f = await fixture("manual", "provider-error");
    let passed = false;
    try {
      const terminal = await f.launch(false, false);
      await terminal.sendText("/compact");
      await terminal.waitForText("Compaction failed. Try /compact again.", 15_000);
      expect(f.durable()).toBe(0);
      f.phase("followup");
      await terminal.sendText("/compact");
      await until(() => f.durable() === 1, "checkpoint after recovery compact");
      await terminal.waitForPane((pane) => !ACTIVITY.test(pane) && hasEmptyComposer(pane), 10_000);

      const before = new Set(traceReportNames(f.root));
      await terminal.sendText("/trace");
      const report = await waitForNewTraceReport(f.root, before);

      // No FX_TRACE_LOG was configured, so the opt-in trace log tail is absent
      // while the always-on compaction records still carry the full story.
      expect(report.all("trace_log")).toEqual([]);
      const compaction = report.one("compaction");
      expect(compaction.failed).toBeGreaterThan(0);
      const events = report.all("compaction_event");
      expect(events).toHaveLength(Number(compaction.retained));
      const names = events.map((event) => event.event);
      for (const name of ["summary_transport_failed", "transaction_failed", "provider_start", "provider_completed", "committed"]) {
        expect(names).toContain(name);
      }
      // Provider error text is secret-masked before it reaches the report.
      expect(events.some((event) => String(event.detail ?? "").includes("[redacted]"))).toBe(true);
      expect(report.text).not.toContain("abcdef0123456789xyz");
      expect(report.problems("compaction").length).toBeGreaterThan(0);
      // The failures are also kept apart from the event window, so later
      // events never push them out of the trace or its problems.
      const kept = report.all("failed_compaction_event");
      expect(kept.length).toBeGreaterThan(0);
      expect(compaction.kept_failures).toBe(kept.length);
      expect(compaction.session_failures).toBeGreaterThanOrEqual(kept.length);
      const keptNames = kept.map((event) => event.event);
      expect(keptNames).toContain("summary_transport_failed");
      expect(keptNames).toContain("transaction_failed");
      expect(kept.every((event) => event.failed === true)).toBe(true);
      expect(report.problems("compaction").map((problem) => problem.event)).toContain("transaction_failed");
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 120_000);

  test("missing credentials keep compaction feedback local without hiding ordinary auth errors", async () => {
    const f = await fixture("manual");
    let passed = false;
    try {
      const terminal = await f.launch(true);
      const authMessage = "fx needs access to Vercel AI Gateway";
      async function authNotices(label: string) {
        await terminal.sendKeys("C-o");
        await terminal.waitForText("esc close · pgup/pgdn scroll", 5000);
        await terminal.sendKeys("End");
        const pane = await terminal.waitForPane((text) => text.includes("esc close · pgup/pgdn scroll") && text.includes(authMessage), 5000);
        writeFileSync(join(f.root, `${label}.txt`), pane);
        await terminal.sendKeys("C-o");
        await terminal.waitForComposer(5000);
        return pane.split(authMessage).length - 1;
      }
      const initialNotices = await authNotices("auth-before");
      expect(initialNotices).toBeGreaterThan(0);
      await terminal.sendText("/compact");
      await terminal.waitForText("Compaction was not started.", 5000);
      expect(f.counts().summaries).toBe(0);
      expect(f.counts().ordinary).toBe(f.seedTurns);
      expect(f.durable()).toBe(0);
      await terminal.sendKeys("Escape");
      expect(await authNotices("auth-after-compaction")).toBe(initialNotices);

      await terminal.sendText("Ordinary request without a credential.");
      await terminal.waitForText(authMessage, 5000);
      expect(await authNotices("auth-after-ordinary")).toBe(initialNotices + 1);
      expect(f.counts().ordinary).toBe(f.seedTurns);
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 60_000);

  test("ordinary held request remains Working without compaction or extra requests", async () => {
    const f = await fixture("ordinary");
    let passed = false;
    try {
      const terminal = await f.launch();
      await terminal.sendText("Ordinary control request.");
      await until(() => f.counts().ordinary === 2, "ordinary held request");
      // The running turn's own row carries its token counts; the starting wait's row, which can still show just
      // after the request left, has none.
      const working = await terminal.waitForPane((pane) => /\(\d+s\) \(↑\d+/.test(pane), 5000);
      expect(working).toMatch(/Working \(\d+s\) \(↑\d+/);
      expect(f.counts().summaries).toBe(0);
      expect(f.durable()).toBe(0);
      f.ordinaryHold.release("ORDINARY_CONTROL_OK_727a");
      await terminal.waitForPane((pane) => pane.includes("ORDINARY_CONTROL_OK_727a") && hasEmptyComposer(pane), 10_000);
      expect(f.counts().ordinary).toBe(2);
      await assertCompactionQuiet(terminal, f.root, "control");
      await f.close();
      passed = true;
    } finally { await f.cleanup(passed); }
  }, 60_000);

  test("auto: steering sent during a turn stays user text through compaction", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-compaction-steering-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
      model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
    }));
    for (let n = 1; n <= 30; n++) {
      writeFileSync(join(workspace, `probe-${n}.txt`), `STEER_PROBE_${n}_8d4 context pressure line\n`.repeat(250));
    }
    const task = "STEER_TASK_8d4: read the probe files and report progress.";
    // Longer than the excerpt compaction used for generated notices.
    const steering = "STEER_RULE_8d4: prefix every progress line with S1>. " +
      "Keep all of this correction. ".repeat(80) + "STEER_END_8d4";
    const ordinaryBodies: string[] = [];
    const summaryBodies: string[] = [];
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      if (request.toolChoice?.type === "none" && request.tools?.length === 0) {
        summaryBodies.push(raw);
        return fakeGatewayFinalText("STEER_SUMMARY_8d4: the probe files are being read.");
      }
      ordinaryBodies.push(raw);
      const n = ordinaryBodies.length;
      if (summaryBodies.length > 0) return fakeGatewayFinalText("STEER_DONE_8d4");
      if (n === 1) return fakeShellRun("steer-window-8d4", "printf STEER_WINDOW_8d4; sleep 3");
      if (n <= 31) return fakeGatewayToolCall(`steer-probe-${n - 1}-8d4`, "read_file", { path: `probe-${n - 1}.txt` });
      return fakeGatewayFinalText("STEER_NOT_COMPACTED_8d4");
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 60000, max_tokens: 4096 }] });
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      TERM: "xterm-256color", AI_GATEWAY_API_KEY: "fake-compaction-key",
      FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_PERMISSION_MODE: "full-access",
      FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    const command = `/usr/bin/env -i ${Object.entries(env)
      .map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)}`;
    let terminal: InstanceType<typeof TmuxSession> | undefined;
    let passed = false;
    try {
      terminal = await TmuxSession.create({
        cmd: command, cwd: workspace, env, isolated: true, remainOnExit: true,
        stderrPath, width: 120, height: 40, startupWaitMs: 0,
      });
      await terminal.waitForStableComposer(15_000);
      await terminal.sendText(task);
      // The command's row shows its steps in short form while it runs.
      await terminal.waitForText("Running printf, sleep", 15_000);
      await terminal.sendText(steering);
      await until(() => summaryBodies.length === 1, "automatic compaction", 60_000);
      await terminal.waitForText("STEER_DONE_8d4", 20_000);

      const steered = ordinaryBodies.filter((body) => body.includes("STEER_RULE_8d4"));
      expect(steered.length).toBeGreaterThan(1);
      expect(steered[0]).toContain("<user_steering>");

      const source = JSON.parse(summaryBodies[0]!).prompt
        .filter((message: { role: string }) => message.role === "user")
        .map((message: { content: { text?: string }[] }) => message.content.map((part) => part.text ?? "").join(""))
        .join("\n");
      const at = source.indexOf("STEER_RULE_8d4");
      expect(at).toBeGreaterThan(-1);
      // Steering is the user's own message, labeled as added during the turn.
      const header = source.slice(source.lastIndexOf("[", at), at);
      expect(header).toBe("[User, added while the assistant worked]\n");
      expect(source).toContain(steering);
      // The task stays the live request, so the summarizer sees it only as context.
      expect(source).toContain(`[Turn in progress]\n[User, this message stays in the conversation after the summary]\n${task}`);

      const log = join(sessionDir(home, onlySessionId(home)), "log.jsonl");
      await until(
        () => parseCompleteJsonlLines<{ kind?: string }>(readFileSync(log, "utf8")).some((line) => line.kind === "turn_committed"),
        "saved turn",
        10_000,
      );
      const handoff = parseCompleteJsonlLines<{ kind?: string; data?: { summary?: string } }>(readFileSync(log, "utf8"))
        .find((line) => line.kind === "compacted")?.data?.summary ?? "";
      expect(handoff.startsWith("fx-compactor-v1\n")).toBe(true);
      const state = JSON.parse(handoff.slice("fx-compactor-v1\n".length));
      // Only the turn in progress was compacted; its steering is kept exactly.
      expect(state.turns).toEqual([]);
      expect(state.open.users).toEqual([steering]);
      expect(state.tool_count).toBeGreaterThan(0);
      expect(state.open.first_tool).toBe(1);

      const afterCompaction = ordinaryBodies.at(-1)!;
      expect(afterCompaction).toContain("<compacted_conversation>");
      expect(afterCompaction).toContain("STEER_END_8d4");
      expect(afterCompaction.split("STEER_TASK_8d4").length - 1).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (!passed) {
        writeFileSync(join(root, "failure.json"), JSON.stringify({ ordinary: ordinaryBodies.length, summaries: summaryBodies.length }, null, 2));
        if (terminal) writeFileSync(join(root, "failure.scrollback.txt"), await terminal.captureFullScrollback());
        console.error(`compaction steering evidence retained: ${root}`);
      }
      await terminal?.kill();
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
    }
  }, 90_000);

  test("manual: Ctrl+O after the turn across a compaction opens without reading the session log", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-compaction-ctrlo-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr");
    const tracePath = join(root, "trace.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
      model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
    }));
    const answers = [
      "CTRLO_OLDER_FIRST_5c1",
      "CTRLO_OLDER_SECOND_5c1",
      Array.from({ length: 40 }, (_, i) => `CTRLO_OLDER_ROW_${i + 1}_5c1`).join("\n\n"),
      "CTRLO_AFTER_COMPACTION_5c1",
    ];
    let turns = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      if (request.toolChoice?.type === "none" && request.tools?.length === 0) {
        return fakeGatewayFinalText("Facts:\nF1: CTRLO_SUMMARY_5c1: earlier turns.");
      }
      turns += 1;
      return fakeGatewayFinalText(answers[Math.min(turns, answers.length) - 1]!);
    });
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      TERM: "xterm-256color", AI_GATEWAY_API_KEY: "fake-compaction-key",
      FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_SOUND: "0", FX_AUTO_UPGRADE: "0", NO_COLOR: "1",
      FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "full_transcript_cache,transcript_window",
    };
    const command = `/usr/bin/env -i ${Object.entries(env)
      .map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)}`;
    const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
    let terminal: InstanceType<typeof TmuxSession> | undefined;
    let passed = false;
    try {
      terminal = await TmuxSession.create({
        cmd: command, cwd: workspace, env, isolated: true, remainOnExit: true,
        stderrPath, width: 100, height: 32, startupWaitMs: 0,
      });
      await terminal.waitForStableComposer(15_000);
      for (const [index, answer] of answers.slice(0, 3).entries()) {
        await terminal.sendText(`Answer ${index + 1}.`);
        await terminal.waitForPane((pane) => pane.includes(answer.split("\n").at(-1)!) && hasEmptyComposer(pane) && turnSettled(pane), 15_000);
      }
      const id = onlySessionId(home);
      await terminal.sendText("/compact");
      await until(() => logLines(home, id).some((line) => line.kind === "compacted"), "the compaction");
      await terminal.waitForPane((pane) => !/Preparing compaction|Compacting/.test(pane) && hasEmptyComposer(pane), 15_000);
      // The turn across the compaction ends, keeping the older cycle in memory
      // so Ctrl+O opens without reading the session log.
      await terminal.sendText("One more turn.");
      await terminal.waitForPane((pane) => pane.includes("CTRLO_AFTER_COMPACTION_5c1") && hasEmptyComposer(pane) && turnSettled(pane), 15_000);
      expect(trace()).not.toContain("archive_loaded");
      expect(trace()).not.toContain("dropped entries=");
      const openAt = trace().length;
      await terminal.sendKeys("C-o");
      await terminal.waitForText("esc close", 15_000);
      await terminal.waitForText("CTRLO_OLDER_ROW_40_5c1", 15_000);
      const atOpen = trace().slice(openAt);
      await terminal.sendKeys("Escape");
      await terminal.waitForComposer(15_000);
      // The open shows the older cycle without reading the log.
      expect(atOpen).not.toContain("archive_read_started");
      expect(atOpen).not.toContain("archive_loaded");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (!passed) {
        writeFileSync(join(root, "failure.trace.log"), trace());
        if (terminal) writeFileSync(join(root, "failure.scrollback.txt"), await terminal.captureFullScrollback());
        console.error(`compaction Ctrl+O evidence retained: ${root}`);
      }
      await terminal?.kill();
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
    }
  }, 90_000);

  test("manual: a summary the gateway rejects for a login another fx renewed is sent again with the renewed login", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-compact-renewed-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
      model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
    }));
    const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    writeFxLogin(home, issuer.issuerUrl, "launch-token");
    const summaryTokens: string[] = [];
    // Older turns outside the kept suffix, so /compact has work to do.
    const seedTurns = 3;
    let seeded = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      if (request.toolChoice?.type === "none" && request.tools?.length === 0) {
        // The gateway records each request before it answers.
        const token = bearer(gateway.requests.at(-1)!.headers);
        summaryTokens.push(token);
        if (token === "launch-token") {
          // Another fx renewed the shared login after /compact read it.
          rotateFxLogin(home, "rotated-token");
          return Response.json({ error: { message: "token expired" } }, { status: 401 });
        }
        return fakeGatewayFinalText(HANDOFF);
      }
      if (seeded < seedTurns) {
        const seedRead = `seed-read-${seeded + 1}`;
        if (!raw.includes(`"${seedRead}"`)) return fakeGatewayToolCall(seedRead, "read_file", { path: "seed-notes.txt" });
        seeded++;
        const head = seeded === 1 ? HEAD : `HISTORY_MIDDLE_${seeded}`;
        const seedLine = "history alpha beta gamma delta sample line\n";
        return fakeGatewayFinalText(`${head}\n${nonRepeatingText(seedLine.length * 400, seeded * 1000, seedLine)}SEED_DONE_${seeded}${seeded === seedTurns ? `\n${TAIL}` : ""}`);
      }
      return fakeGatewayFinalText(FOLLOWUP);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
    let terminal: InstanceType<typeof TmuxSession> | undefined;
    let passed = false;
    try {
      terminal = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        isolated: true,
        env: {
          HOME: home, TMPDIR: root, FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
          FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl, FX_OAUTH_CLIENT_ID: "test-client", FX_NO_OPEN_BROWSER: "1",
        },
      });
      await terminal.waitForStableComposer(20_000);
      for (let turn = 1; turn <= seedTurns; turn++) {
        await terminal.sendText(`Read the seed notes, part ${turn}.`);
        await terminal.waitForPane((pane) => pane.includes(`SEED_DONE_${turn}`) && hasEmptyComposer(pane) && turnSettled(pane), 20_000);
      }
      await terminal.sendText("/compact");
      await until(() => summaryTokens.length >= 2, "the renewed summary request");
      await terminal.waitForPane((pane) => !ACTIVITY.test(pane) && hasEmptyComposer(pane), 15_000);
      // One refused summary request, then every request with the renewed login.
      expect(summaryTokens[0]).toBe("launch-token");
      expect(summaryTokens.slice(1).length).toBeGreaterThan(0);
      expect(summaryTokens.slice(1).every((token) => token === "rotated-token")).toBe(true);
      expect(issuer.refreshes).toHaveLength(0);
      expect(await terminal.capturePane()).not.toContain("Compaction failed");
      // The next request carries the compacted context.
      await terminal.sendText("Follow the latest request.");
      await terminal.waitForPane((pane) => pane.includes(FOLLOWUP) && hasEmptyComposer(pane), 15_000);
      expect(gateway.requests.at(-1)!.body).toContain("INTERNAL_HANDOFF_4e12");
      passed = true;
    } finally {
      await terminal?.kill();
      gateway.stop();
      issuer.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
    }
  }, 90_000);
});

// Core keeps a turn's tool calls in one presentation group until the model
// writes text, so the calls after a notice in the middle of the turn share
// the group of the calls before it. The main screen draws them below the
// notice. These notices are not saved, so after `--resume` the calls share
// one row again.
const NOTICE_PROMPT = "Read the three files.";
const NOTICE_DONE = "NOTICE_ROWS_DONE_7c1a";
const NOTICE_REJECTION = "REJECTED_9d2e";
const NOTICE_HANDOFF = "Facts:\nF1: NOTICE_ROWS_HANDOFF_51aa: the user asked to read three files.";
// fx measures a request as a whole, tool catalog included, and compacts when
// that estimate reaches 10% of the usable input: the window less the 8192
// tokens kept for output. This turn must compact once, after a.txt's preview
// and before the calls that follow, so the point sits between them. Measured
// here: about 6.4k for the turn's first request, 8.5k with a.txt's preview of
// one-letter words, and 6.2k to 6.8k for the requests after the compaction.
// The point, 7.6k, is about 0.9k from either side, so a tool catalog that
// grows by less than that still yields one compaction.
const NOTICE_AUTO_COMPACT_AT_TOKENS = 7_600;
const NOTICE_AUTO_CONTEXT_WINDOW = NOTICE_AUTO_COMPACT_AT_TOKENS * 10 + 8192;
const NOTICE_CLOCK = /\((?:\d+h)?(?:\d+m)?\d+s\)/g;

type NoticeMiddle = "overflow" | "auto" | "provider-error" | "effort" | "empty-reply";
const NOTICE_EMPTY_REPLY = "The model stopped without a reply (provider reason: UNEXPECTED_TOOL_CALL). Asking it to continue.";

/// The rows from the turn's prompt to its answer, without blank rows and
/// with clocks as `(Ns)`, so live and resumed screens compare row for row.
function noticeTurnRows(grid: string[]): string[] {
  const rows = grid.map((row) => row.trimEnd().replace(NOTICE_CLOCK, "(Ns)")).filter((row) => row !== "");
  const start = rows.findLastIndex((row) => row === `┃ ${NOTICE_PROMPT}`);
  const end = rows.findLastIndex((row) => row.includes(NOTICE_DONE));
  expect(start).toBeGreaterThanOrEqual(0);
  expect(end).toBeGreaterThan(start);
  return rows.slice(start, end + 1);
}

function noticeTurnDone(pane: string): boolean {
  return pane.includes(NOTICE_DONE) && hasEmptyComposer(pane) && turnSettled(pane) && /Explored \d+ files/.test(pane);
}

/// Reads a.txt, shows the notice `middle` makes, reads b.txt and then c.txt,
/// and answers. Returns the turn's rows live, in Ctrl+O, and after
/// `--resume last`.
async function readAroundNotice(middle: NoticeMiddle) {
  const compacts = middle === "overflow" || middle === "auto";
  const root = mkdtempSync(join(tmpdir(), "fx-notice-rows-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  const oneLetterWords = Array.from({ length: 1000 }, () => "a b c d e f g h i j k l m n o p q r s t").join("\n");
  writeFileSync(join(workspace, "a.txt"), middle === "auto" ? `${oneLetterWords}\n` : "alpha\n");
  writeFileSync(join(workspace, "b.txt"), "bravo\n");
  writeFileSync(join(workspace, "c.txt"), "charlie\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
    model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
    ...(middle === "auto" ? { auto_compact_percent: 10 } : {}),
  }));
  // The earlier turn gives compaction something to fold. It reports no
  // usage, since fx would scale its later size estimates by it.
  const seedLines = middle === "auto" ? 40 : 1600;
  const seedLine = "history alpha beta gamma delta sample line\n";
  const seedReply = `${nonRepeatingText(seedLine.length * seedLines, 0, seedLine)}SEED_DONE`;
  let seeding = compacts;
  let steps = 0;
  let releaseSecondRead = () => {};
  const secondReadReleased = new Promise<void>((resolve) => { releaseSecondRead = resolve; });
  const thirdRead = heldReadFileCall("read_c", "c.txt");
  const turnSteps: Array<() => Response | Promise<Response>> = [
    () => fakeGatewayToolCall("read_a", "read_file", { path: "a.txt" }),
    ...(middle === "overflow" ? [() => Response.json({ error: {
      type: "invalid_request_error", code: "context_length_exceeded",
      message: "This model's maximum context length is 128000 tokens. The request exceeds the context window.",
    } }, { status: 400 })] : []),
    ...(middle === "provider-error" ? [() => Response.json({ error: {
      type: "invalid_request_error", message: NOTICE_REJECTION,
    } }, { status: 403 })] : []),
    // No text and no call, with a reason the AI SDK folds into `other`.
    ...(middle === "empty-reply" ? [() => fakeGatewaySse([
      { type: "finish", finishReason: { unified: "other", raw: "UNEXPECTED_TOOL_CALL" } },
    ])] : []),
    middle === "effort"
      ? async () => {
        await secondReadReleased;
        return fakeGatewayToolCall("read_b", "read_file", { path: "b.txt" });
      }
      : () => fakeGatewayToolCall("read_b", "read_file", { path: "b.txt" }),
    () => thirdRead.response,
    () => fakeGatewayFinalText(NOTICE_DONE),
  ];
  const gateway = startDynamicFakeGateway((raw) => {
    const request = JSON.parse(raw);
    // A summary request can keep the conversation's tools for the cache,
    // so its instruction marks it too.
    const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
      raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
    if (summary) return fakeGatewayFinalText(NOTICE_HANDOFF);
    if (seeding) {
      if (!raw.includes('"seed-read"')) return fakeGatewayToolCall("seed-read", "read_file", { path: "seed-notes.txt" });
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: seedReply },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    const next = turnSteps[steps++];
    return next ? next() : new Response("unexpected request", { status: 500 });
  }, { models: [{
    id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"],
    context_window: middle === "auto" ? NOTICE_AUTO_CONTEXT_WINDOW : 128000, max_tokens: 8192,
    reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
  }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    TERM: "xterm-256color", AI_GATEWAY_API_KEY: "synthetic-notice-key",
    FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1",
    FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  const stderrPaths: string[] = [];
  let terminal: InstanceType<typeof TmuxSession> | undefined;
  async function launch(args: string) {
    const stderrPath = join(root, `terminal-${stderrPaths.length + 1}.stderr`);
    stderrPaths.push(stderrPath);
    const command = `/usr/bin/env -i ${Object.entries(env).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)} ${args}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true,
      stderrPath, width: 100, height: 40, startupWaitMs: 0,
    });
    await terminal.waitForStableComposer(20_000);
    return terminal;
  }
  let passed = false;
  try {
    const live = await launch("");
    if (seeding) {
      await live.sendText("Seed one turn.");
      await live.waitForPane((pane) => pane.includes("SEED_DONE") && hasEmptyComposer(pane) && turnSettled(pane), 20_000);
      seeding = false;
    }
    await live.sendText(NOTICE_PROMPT);
    if (middle === "provider-error") {
      await live.waitForPane((pane) => pane.includes(NOTICE_REJECTION) && pane.includes("press esc"), 15_000);
      await live.sendKeys("Enter");
    } else if (middle === "effort") {
      // The step after the first read keeps the row on Running.
      await live.waitForPane((pane) => pane.includes("● Read a.txt") && /Running \(/.test(pane), 15_000);
      await until(() => steps === 2, "the second read's request");
      await live.sendText("/effort high");
      await live.waitForText("Next turn will use reasoning effort high", 10_000);
      releaseSecondRead();
    }
    await live.waitForText("Preparing to read c.txt · 1 completed", 15_000);
    thirdRead.finish();
    const livePane = await live.waitForPane(noticeTurnDone, 20_000);
    expect(livePane).not.toContain("Preparing to read");
    expect(livePane).not.toContain("Pending read");
    const liveRows = noticeTurnRows(livePane.split("\n"));
    await live.sendKeys("C-o");
    await live.waitForText("esc close · pgup/pgdn scroll", 5000);
    await live.sendKeys("End");
    const fullRows = (await live.waitForPane((pane) => pane.includes(NOTICE_DONE) && pane.includes("esc close"), 5000)).split("\n");
    if (middle === "auto") {
      // The first file fills several pages of the full transcript.
      let page = fullRows.join("\n");
      for (let i = 0; i < 20 && !page.includes("● Read a.txt"); i++) {
        await live.sendKeys("PageUp");
        page = await live.waitForPane((pane) => pane !== page, 5000);
      }
      fullRows.unshift(...page.split("\n"));
    }
    await live.sendKeys("C-o");
    await live.waitForComposer(5000);
    await live.sendText("/quit");
    expect(await live.waitForSessionEnd(10_000)).toBe(true);
    await live.kill();

    const resumed = await launch("--resume last");
    const resumedRows = noticeTurnRows((await resumed.waitForPane(noticeTurnDone, 20_000)).split("\n"));
    await resumed.sendText("/quit");
    expect(await resumed.waitForSessionEnd(10_000)).toBe(true);
    for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
    passed = true;
    return { liveRows, livePane, fullRows, resumedRows };
  } finally {
    if (!passed) {
      if (terminal) writeFileSync(join(root, "failure.scrollback.txt"), await terminal.captureFullScrollback());
      console.error(`notice rows evidence retained: ${root}; steps=${steps}`);
    }
    thirdRead.close();
    await terminal?.kill();
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
  }
}

/// Checks that Ctrl+O's page shows each of `marks`, in this order.
function expectFullTranscriptOrder(rows: string[], marks: string[]) {
  const at = marks.map((mark) => rows.findIndex((row) => row.includes(mark)));
  expect(at.every((index) => index >= 0), rows.join("\n")).toBe(true);
  expect(at).toEqual([...at].sort((left, right) => left - right));
}

describe.skipIf(!tmuxAvailable())("tui: tool rows around a notice in the middle of a turn", () => {
  // Live, both post-notice reads fold into one compact row, matching resume.
  const postNoticeReadRows = [
    "● Read b.txt, c.txt",
  ];
  const compactedRows = [
    `┃ ${NOTICE_PROMPT}`,
    "● Read a.txt",
    "✓ Context compacted (Ns)",
    ...postNoticeReadRows,
    `  ${NOTICE_DONE}`,
  ];

  test("overflow: the calls after an in-turn compaction draw below its line, and share one row after resume", async () => {
    const { liveRows, fullRows, resumedRows } = await readAroundNotice("overflow");
    expect(liveRows).toEqual(compactedRows);
    expectFullTranscriptOrder(fullRows, ["● Read a.txt", "Context compacted", "● Read b.txt", "● Read c.txt", NOTICE_DONE]);
    expect(resumedRows).toEqual([`┃ ${NOTICE_PROMPT}`, "● Read a.txt, b.txt, c.txt", `  ${NOTICE_DONE}`]);
  }, 120_000);

  test("auto: the calls after an in-turn compaction draw below its line, and share one row after resume", async () => {
    const { liveRows, fullRows, resumedRows } = await readAroundNotice("auto");
    expect(liveRows).toEqual(compactedRows);
    expectFullTranscriptOrder(fullRows, ["● Read a.txt", "Context compacted", "● Read b.txt", "● Read c.txt", NOTICE_DONE]);
    // This compaction folds the turn's first step into its summary. The log
    // still saves that step (D87), so resume draws it in the shared row.
    expect(resumedRows).toEqual([`┃ ${NOTICE_PROMPT}`, "● Read a.txt, b.txt, c.txt", `  ${NOTICE_DONE}`]);
  }, 120_000);

  test("provider error: the calls after the reason fx showed while it waited draw below it, and share one row after resume", async () => {
    const { liveRows, livePane, fullRows, resumedRows } = await readAroundNotice("provider-error");
    expect(liveRows).toEqual([
      `┃ ${NOTICE_PROMPT}`,
      "● Read a.txt",
      `! ${NOTICE_REJECTION}`,
      ...postNoticeReadRows,
      `  ${NOTICE_DONE}`,
    ]);
    expect(livePane).not.toContain("system:");
    expect(livePane).not.toContain("HTTP 403");
    expect(fullRows.join("\n")).toContain("HTTP 403 · invalid_request_error");
    expectFullTranscriptOrder(fullRows, ["● Read a.txt", NOTICE_REJECTION, "● Read b.txt", "● Read c.txt", NOTICE_DONE]);
    expect(resumedRows).toEqual([`┃ ${NOTICE_PROMPT}`, "● Read a.txt, b.txt, c.txt", `  ${NOTICE_DONE}`]);
  }, 120_000);

  test("/effort during the turn: the calls after its line draw below it, and share one row after resume", async () => {
    const { liveRows, fullRows, resumedRows } = await readAroundNotice("effort");
    expect(liveRows).toEqual([
      `┃ ${NOTICE_PROMPT}`,
      "● Read a.txt",
      `» Next turn will use reasoning effort high for ${FAKE_GATEWAY_MODEL}`,
      ...postNoticeReadRows,
      `  ${NOTICE_DONE}`,
    ]);
    expectFullTranscriptOrder(fullRows, ["● Read a.txt", "Next turn will use reasoning effort high", "● Read b.txt", "● Read c.txt", NOTICE_DONE]);
    expect(resumedRows).toEqual([`┃ ${NOTICE_PROMPT}`, "● Read a.txt, b.txt, c.txt", `  ${NOTICE_DONE}`]);
  }, 120_000);

  test("empty reply: the calls after fx asked the model to continue draw below that line, and share one row after resume", async () => {
    const { liveRows, fullRows, resumedRows } = await readAroundNotice("empty-reply");
    expect(liveRows).toEqual([
      `┃ ${NOTICE_PROMPT}`,
      "● Read a.txt",
      `  ${NOTICE_EMPTY_REPLY}`,
      ...postNoticeReadRows,
      `  ${NOTICE_DONE}`,
    ]);
    expectFullTranscriptOrder(fullRows, ["● Read a.txt", "The model stopped without a reply", "● Read b.txt", "● Read c.txt", NOTICE_DONE]);
    expect(resumedRows).toEqual([`┃ ${NOTICE_PROMPT}`, "● Read a.txt, b.txt, c.txt", `  ${NOTICE_DONE}`]);
  }, 120_000);
});

// A real model writes the summary of an automatic compaction that starts in
// the middle of a turn. Opt in with FX_E2E_REAL_API=1 and an AI Gateway
// credential; FX_COMPACTION_LIVE_MODEL picks another model.
const LIVE_MODEL = process.env.FX_COMPACTION_LIVE_MODEL ?? "anthropic/claude-haiku-4.5";
const LIVE = process.env.FX_E2E_REAL_API === "1" && HAS_API_KEY;
// The turn row names its phase: thinking, running a tool, or generating.
const LIVE_TURN_CLOCK = /(?:Working|Thinking|Running|Generating) \(((?:\d+h)?(?:\d+m)?\d+s)\)/;
const LIVE_PROMPT = "Use read_file to read part1.txt, then part2.txt, then part3.txt, one file per step. Then reply with the single word DONE.";

describe.skipIf(!tmuxAvailable() || !LIVE)("tui: compaction activity with a live model", () => {
  test("live: compaction in the middle of a turn counts from zero with its count, and the turn clock goes on from where it stopped", async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-live-compaction-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    // The earlier turn holds about 5k tokens and each part about 6k, so the
    // turn's first request stays under 10% of the model's usable input and a
    // later request in the same turn crosses it.
    const body = (tag: string, lines: number) => Array.from({ length: lines }, (_, line) =>
      `${tag} ${line}: notes on the river survey, gauge readings, and weather by the bank`).join("\n");
    writeFileSync(join(workspace, "seed.txt"), body("seed", 200));
    for (const part of [1, 2, 3]) {
      writeFileSync(join(workspace, `part${part}.txt`), `${body(`part${part}`, 300)}\n`);
    }
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
      model: LIVE_MODEL, auto_compact_percent: 10, auto_upgrade: false,
    }));
    // A local gateway plays the earlier turn, so only this turn and its
    // compaction reach the live model.
    const seedGateway = startDynamicFakeGateway((raw) => raw.includes('"seed-read"')
      ? fakeGatewayFinalText("SEED_OK")
      : fakeGatewayToolCall("seed-read", "read_file", { path: "seed.txt" }),
    { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 200000, max_tokens: 64000 }] });
    const stderrPath = join(root, "terminal.stderr");
    const tracePath = join(root, "terminal.trace");
    let terminal: InstanceType<typeof TmuxSession> | undefined;
    const samples: { at: number; turn?: number; compaction?: number; percent?: number }[] = [];
    let passed = false;
    try {
      const seed = bunSpawnFx(["ask", "--json", "--auto", "Read seed.txt."], {
        cwd: workspace, stdin: "ignore", stdout: "pipe", stderr: "pipe",
        env: {
          PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root, AI_GATEWAY_API_KEY: "synthetic-seed-key",
          FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0",
          FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: seedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: seedGateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: seedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${seedGateway.baseUrl}/coding-agent/v1/models`,
        },
      });
      const [seedCode, seedOut] = await Promise.all([seed.exited, new Response(seed.stdout).text()]);
      expect(seedCode).toBe(0);
      const sessionId = JSON.parse(seedOut).session_id as string;

      terminal = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(sessionId)}`,
        cwd: workspace,
        env: {
          HOME: home, TMPDIR: root,
          AI_GATEWAY_API_KEY: process.env.AI_GATEWAY_API_KEY,
          VERCEL_OIDC_TOKEN: process.env.VERCEL_OIDC_TOKEN,
          FX_E2E_DISABLE_DOTENV: "1", FX_AUTO_UPGRADE: "0", FX_MODEL: LIVE_MODEL,
          FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "compaction,worker",
        },
        isolated: true, width: 100, height: 32, stderrPath, startupWaitMs: 0,
      });
      await terminal.waitForStableComposer(30_000);
      const sent = Date.now();
      await terminal.sendText(LIVE_PROMPT);
      let pane = "";
      // The model may take more or fewer steps; the test waits for the turn
      // to end, which leaves its summary line after the prompt.
      const finished = (text: string) => turnSummarySeconds(text, "one file per step") !== null && hasEmptyComposer(text);
      while (Date.now() - sent < 240_000) {
        pane = await terminal.capturePane();
        const turn = LIVE_TURN_CLOCK.exec(pane);
        const compaction = COMPACTION_CLOCK.exec(pane);
        samples.push({
          at: Date.now() - sent,
          turn: turn ? clockSeconds(turn[1]!) : undefined,
          compaction: compaction ? clockSeconds(compaction[2]!) : undefined,
          percent: compaction ? Number(compaction[1]) : undefined,
        });
        if (finished(pane)) break;
        await Bun.sleep(100);
      }
      expect(finished(pane)).toBe(true);

      // Each stretch of compaction rows, with the turn clock's last reading
      // before it, how long before the stretch that was, and the turn
      // clock's first reading after it.
      type Episode = { before?: number; gap: number; first: number; most: number; percents: number[]; after?: number };
      const episodes: Episode[] = [];
      let lastTurn: { seconds: number; at: number } | undefined;
      let compacting = false;
      for (const sample of samples) {
        if (sample.compaction !== undefined) {
          if (!compacting) {
            episodes.push({
              before: lastTurn?.seconds, gap: lastTurn ? sample.at - lastTurn.at : 0,
              first: sample.compaction, most: sample.compaction, percents: [],
            });
          }
          compacting = true;
          const episode = episodes.at(-1)!;
          episode.most = Math.max(episode.most, sample.compaction);
          if (sample.percent !== undefined && episode.percents.at(-1) !== sample.percent) episode.percents.push(sample.percent);
          continue;
        }
        compacting = false;
        if (sample.turn === undefined) continue;
        const open = episodes.at(-1);
        if (open && open.after === undefined) open.after = sample.turn;
        lastTurn = { seconds: sample.turn, at: sample.at };
      }
      console.log(`live compaction with ${LIVE_MODEL}: ${JSON.stringify(episodes)}`);
      expect(episodes.length).toBeGreaterThan(0);
      // At least one compaction came after the turn had shown its clock.
      expect(episodes.some((episode) => episode.before !== undefined && episode.after !== undefined)).toBe(true);
      for (const episode of episodes) {
        expect(episode.first).toBeLessThanOrEqual(1);
        // The count only goes up, and it moves while the summary streams in.
        for (let i = 1; i < episode.percents.length; i++) expect(episode.percents[i]!).toBeGreaterThan(episode.percents[i - 1]!);
        expect(episode.percents.some((value) => value > 0)).toBe(true);
        if (episode.before === undefined || episode.after === undefined) continue;
        // The turn goes on from where it stopped: at most the seconds from
        // its last reading to the compaction, plus one for each sampling
        // edge. The compaction's own seconds are not in it.
        expect(episode.after).toBeGreaterThanOrEqual(episode.before);
        expect(episode.after).toBeLessThanOrEqual(episode.before + Math.ceil(episode.gap / 1000) + 2);
      }
      // The finished turn's duration leaves out the compaction too: about
      // what the turn clock last showed.
      const total = turnSummarySeconds(pane, "one file per step")!;
      console.log(`live turn: clock last ${lastTurn?.seconds}s, summary ${total}s`);
      expect(total).toBeGreaterThanOrEqual(lastTurn!.seconds - 1);
      expect(total).toBeLessThanOrEqual(lastTurn!.seconds + 2);
      // Each compaction leaves a line; the longest one's shows about the
      // time its row showed last.
      const lines = compactedSeconds(await terminal.captureFullScrollback());
      console.log(`live compacted lines: ${JSON.stringify(lines)}`);
      expect(lines.length).toBeGreaterThanOrEqual(episodes.length);
      const longest = Math.max(...episodes.map((episode) => episode.most));
      expect(lines.some((seconds) => seconds >= longest && seconds <= longest + 2)).toBe(true);
      expect(checkpoints(readFileSync(join(sessionDir(home, sessionId), "log.jsonl")))).toBeGreaterThan(0);
      await terminal.sendText("/quit");
      expect(await terminal.waitForSessionEnd(10_000)).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (!passed) {
        writeFileSync(join(root, "samples.json"), JSON.stringify(samples, null, 2));
        if (terminal) writeFileSync(join(root, "failure.scrollback.txt"), await terminal.captureFullScrollback());
        console.error(`live compaction evidence retained: ${root}`);
      }
      await terminal?.kill();
      seedGateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
    }
  }, 300_000);
});

// After a compaction the model reopens saved calls by their IDs. Each row
// says what the saved call did, from the record's head, and never its ID,
// not even in Ctrl+O, since a person can't use it.
/// A saved record's ID in parentheses, such as "(T1)" or "(M1)", which no row shows.
const RECORD_ID = /\([TML]\d+\)/;
const REOPEN_HANDOFF = "Facts:\nF1: REOPEN_ROWS_HANDOFF_3f0b: the user seeded three saved calls.";
/// A call the fake gateway sends. One with `providerResult` ran at the
/// provider, as AI Gateway's own web search does, which sends its result too.
type ReopenCall = { id: string; name: string; input: Record<string, unknown>; providerResult?: unknown };
type ReopenTurn = { prompt: string; done: string; calls: ReopenCall[]; rows: string[]; full: string[] };
const REOPEN_SEED: ReopenTurn = {
  prompt: "Seed the saved calls.", done: "SEED_ROWS_DONE_0a1", rows: [], full: [],
  calls: [
    { id: "seed-read", name: "read_file", input: { path: "src/client.rs" } },
    { id: "seed-grep", name: "grep_files", input: { pattern: "ws.ping", path: "src" } },
    { id: "seed-log", name: "shell", input: { action: "run", command: "git log --oneline" } },
    // Large outputs, so the compaction cannot keep the turn. No later turn
    // opens them, so Ctrl+O's last pages stay short.
    { id: "seed-bulk-1", name: "read_file", input: { path: "bulk-1.txt" } },
    { id: "seed-bulk-2", name: "read_file", input: { path: "bulk-2.txt" } },
  ],
};
// A compaction keeps the newest turn, so the seed turn needs one after it.
const REOPEN_NOTE: ReopenTurn = { prompt: "Note the seed.", done: "NOTE_ROWS_DONE_5f6", rows: [], full: [], calls: [] };
const REOPEN_TURNS: ReopenTurn[] = [
  {
    // Two reads next to each other share one row; Ctrl+O names each one.
    prompt: "Reopen two.", done: "FOLD_ROWS_DONE_1b2",
    calls: [
      { id: "fold-read", name: "read_tool_result", input: { handle: "T1" } },
      { id: "fold-grep", name: "read_tool_result", input: { handle: "T2" } },
    ],
    rows: ["● Re-read 2 earlier results from before compaction"],
    full: ["● Read earlier output from client.rs", "● Read earlier search results for \"ws.ping\""],
  },
  {
    prompt: "Reopen by query.", done: "QUERY_ROWS_DONE_2c3",
    calls: [{ id: "query-grep", name: "read_tool_result", input: { handle: "T2", query: "ws.ping" } }],
    rows: ["● Read earlier search results for \"ws.ping\""],
    full: ["● Read earlier search results for \"ws.ping\""],
  },
  {
    // A later page does not hold the record's first line.
    prompt: "Reopen a later page.", done: "PAGE_ROWS_DONE_3d4",
    calls: [{ id: "page-log", name: "read_tool_result", input: { handle: "T3", start_byte: 30 } }],
    // The command's short form, as its own row showed it: "Ran git log --oneline".
    rows: ["● Read earlier output from git log --oneline"],
    full: ["● Read earlier output from git log --oneline"],
  },
  {
    prompt: "Reopen the turn.", done: "TURN_ROWS_DONE_4e5",
    calls: [{ id: "turn-open", name: "read_tool_result", input: { handle: "M1" } }],
    rows: ["● Read an earlier turn"],
    full: ["● Read an earlier turn"],
  },
];

type ReopenScenario = {
  seed: ReopenTurn;
  turns: ReopenTurn[];
  /// The text of each workspace file the seed reads, by path.
  files: Record<string, string>;
  /// The workspace's `.fx.json`, when the scenario needs one.
  project?: Record<string, unknown>;
  /// The widths the terminal takes after the reopening turns, in order.
  resizes?: number[];
  /// Texts that no byte fx writes may hold. Each run records its terminal
  /// output (`FX_RECORD`), and the result names, for each run, the ones its
  /// tape holds.
  neverWritten?: string[];
};
const BULK_TEXT = "history alpha beta gamma delta sample line and some more words here\n".repeat(390);
const REOPEN_ROWS: ReopenScenario = {
  seed: REOPEN_SEED, turns: REOPEN_TURNS,
  files: { "src/client.rs": "fn keepalive() { ws.ping(); }\n", "bulk-1.txt": BULK_TEXT, "bulk-2.txt": BULK_TEXT },
};
// Over the workspace's 4 KiB budget a result gets a stored copy, so the
// transcript drops each reopened result once its call ends and keeps only
// what the row needs. Twelve 4 KiB reads still make the seed too large for
// a compaction to keep.
const LARGE_READS = 12;
const LARGE_SEED: ReopenTurn = {
  prompt: "Seed the large saved calls.", done: "LARGE_SEED_DONE_6a7", rows: [], full: [],
  calls: Array.from({ length: LARGE_READS }, (_, index) => ({
    id: `large-seed-${index + 1}`, name: "read_file", input: { path: `large-${index + 1}.txt` },
  })),
};
const LARGE_TURNS: ReopenTurn[] = [
  {
    prompt: "Reopen two large.", done: "LARGE_FOLD_DONE_7b8",
    calls: [
      { id: "large-fold-1", name: "read_tool_result", input: { handle: "T1" } },
      { id: "large-fold-2", name: "read_tool_result", input: { handle: "T2" } },
    ],
    rows: ["● Re-read 2 earlier results from before compaction"],
    full: ["● Read earlier output from large-1.txt", "● Read earlier output from large-2.txt"],
  },
  {
    prompt: "Reopen one large.", done: "LARGE_ONE_DONE_8c9",
    calls: [{ id: "large-one", name: "read_tool_result", input: { handle: "T3" } }],
    rows: ["● Read earlier output from large-3.txt"],
    full: ["● Read earlier output from large-3.txt"],
  },
];
const REOPEN_LARGE_ROWS: ReopenScenario = {
  seed: LARGE_SEED, turns: LARGE_TURNS,
  files: Object.fromEntries(Array.from({ length: LARGE_READS }, (_, index) => [`large-${index + 1}.txt`, BULK_TEXT])),
  project: { max_tool_result_bytes: 4096 },
  resizes: [40, 120],
};

// MCP tool names whose part after `mcp_<server>_` holds a color change and
// a link, and a provider's own web search. The rows name each, and show the
// escapes as text (RULES.md S8).
const COLORED_MCP_TOOL = "mcp_s_\x1b[31mboom";
const LINKED_MCP_TOOL = "mcp_s_\x1b]8;;https://evil.example\x07click\x1b]8;;\x07";
const HOSTILE_SEED: ReopenTurn = {
  prompt: "Seed the hostile saved calls.", done: "HOSTILE_SEED_DONE_9d0", rows: [], full: [],
  calls: [
    { id: "hostile-colored", name: "toolbox", input: { run: COLORED_MCP_TOOL, arguments: {} } },
    { id: "hostile-linked", name: "toolbox", input: { run: LINKED_MCP_TOOL, arguments: {} } },
    {
      id: "hostile-search", name: "exa_search", input: { query: "zig 0.17" },
      providerResult: { results: [{ title: "Zig 0.17", url: "https://ziglang.org", text: "zig 0.17 notes" }] },
    },
    { id: "hostile-bulk-1", name: "read_file", input: { path: "bulk-1.txt" } },
    { id: "hostile-bulk-2", name: "read_file", input: { path: "bulk-2.txt" } },
  ],
};
const HOSTILE_TURNS: ReopenTurn[] = [
  {
    prompt: "Reopen the colored tool.", done: "HOSTILE_COLORED_DONE_0e1",
    calls: [{ id: "reopen-colored", name: "read_tool_result", input: { handle: "T1" } }],
    rows: ["● Read earlier output from S to \\x1b[31mboom"],
    full: ["● Read earlier output from S to \\x1b[31mboom"],
  },
  {
    prompt: "Reopen the linked tool.", done: "HOSTILE_LINKED_DONE_1f2",
    calls: [{ id: "reopen-linked", name: "read_tool_result", input: { handle: "T2" } }],
    rows: ["● Read earlier output from S to \\x1b]8;;https://evil.example\\x07click\\x1b]8;;\\x07"],
    full: ["● Read earlier output from S to \\x1b]8;;https://evil.example\\x07click\\x1b]8;;\\x07"],
  },
  {
    prompt: "Reopen the provider search.", done: "HOSTILE_SEARCH_DONE_2a3",
    calls: [{ id: "reopen-search", name: "read_tool_result", input: { handle: "T3" } }],
    rows: ["● Read earlier search results for \"zig 0.17\""],
    full: ["● Read earlier search results for \"zig 0.17\""],
  },
];
const REOPEN_HOSTILE_ROWS: ReopenScenario = {
  seed: HOSTILE_SEED, turns: HOSTILE_TURNS,
  files: { "bulk-1.txt": BULK_TEXT, "bulk-2.txt": BULK_TEXT },
  // The raw escapes of the tool names, which fx shows only as text.
  neverWritten: ["\x1b[31mboom", "\x1b]8;;https://evil.example"],
};

/// Where a run of `reopenSavedCalls` records its terminal output, beside
/// its stderr.
function tapePathOf(stderrPath: string): string {
  return stderrPath.replace(/\.stderr$/, ".fxtape");
}

/// The rows between a turn's prompt and its reply.
function reopenTurnRows(text: string, turn: ReopenTurn): string[] {
  const rows = text.split("\n").map((row) => row.trimEnd()).filter((row) => row !== "");
  const start = rows.findLastIndex((row) => row === `┃ ${turn.prompt}`);
  expect(start).toBeGreaterThanOrEqual(0);
  const end = rows.findIndex((row, index) => index > start && row.includes(turn.done));
  expect(end).toBeGreaterThan(start);
  return rows.slice(start + 1, end);
}

/// `row` as a terminal `cols` wide shows it: whole, or cut short with an
/// ellipsis.
function expectRowFits(shown: string, row: string, cols: number) {
  expect(shown.length).toBeLessThanOrEqual(cols);
  if (shown === row) return;
  expect(shown.endsWith("…")).toBe(true);
  expect(row.startsWith(shown.slice(0, -1).trimEnd())).toBe(true);
}

async function reopenSavedCalls(cols: number, scenario: ReopenScenario = REOPEN_ROWS) {
  const root = mkdtempSync(join(tmpdir(), "fx-reopen-rows-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(join(workspace, "src"), { recursive: true });
  for (const [path, text] of Object.entries(scenario.files)) writeFileSync(join(workspace, path), text);
  if (scenario.project) writeFileSync(join(workspace, ".fx.json"), JSON.stringify(scenario.project));
  const git = (...args: string[]) => execFileSync("git", ["-c", "user.name=Example", "-c", "user.email=example@example.com", ...args], { cwd: workspace, stdio: "ignore" });
  git("init", "-q");
  git("commit", "-q", "--allow-empty", "-m", "Add the client");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false, sandbox: "none" }));
  const turns = [scenario.seed, REOPEN_NOTE, ...scenario.turns];
  const gateway = startDynamicFakeGateway((raw) => {
    const request = JSON.parse(raw);
    const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
      raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
    if (summary) return fakeGatewayFinalText(REOPEN_HANDOFF);
    // Each prompt comes after the one before, so the newest one the request
    // holds is the turn it is for.
    const turn = turns.findLast((candidate) => raw.includes(candidate.prompt));
    if (!turn) return new Response("unexpected request", { status: 500 });
    if (turn.calls.length > 0 && !raw.includes(`"${turn.calls[0]!.id}"`)) {
      return fakeGatewaySse([
        ...turn.calls.flatMap((call) => call.providerResult === undefined
          ? [{ type: "tool-call", toolCallId: call.id, toolName: call.name, input: call.input }]
          : [
            { type: "tool-call", toolCallId: call.id, toolName: call.name, input: call.input, providerExecuted: true },
            { type: "tool-result", toolCallId: call.id, toolName: call.name, result: call.providerResult, providerExecuted: true },
          ]),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    // No reply reports usage, since fx would scale its size estimates by it
    // and then find nothing to compact.
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: turn.done },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  // A window small enough that the seed turn does not fit in what a
  // compaction keeps, so its calls become records.
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    TERM: "xterm-256color", AI_GATEWAY_API_KEY: "synthetic-reopen-key",
    FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1",
    FX_PERMISSION_MODE: "full-access",
    FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  const stderrPaths: string[] = [];
  let terminal: InstanceType<typeof TmuxSession> | undefined;
  async function launch(args: string) {
    const stderrPath = join(root, `terminal-${stderrPaths.length + 1}.stderr`);
    stderrPaths.push(stderrPath);
    const launchEnv = scenario.neverWritten ? { ...env, FX_RECORD: tapePathOf(stderrPath) } : env;
    const command = `/usr/bin/env -i ${Object.entries(launchEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)} ${args}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true,
      stderrPath, width: cols, height: 90, startupWaitMs: 0,
    });
    await terminal.waitForStableComposer(20_000);
    return terminal;
  }
  // A turn has ended once its summary line shows after its reply.
  const settled = (done: string) => (pane: string) => pane.includes(done) && hasEmptyComposer(pane) && turnSettled(pane) &&
    /^  (?:[^\n]* · )?\d+s(?: \(↑[^\n]*\))?$/m.test(pane.slice(pane.lastIndexOf(done)));
  let passed = false;
  try {
    const live = await launch("");
    await live.sendText(scenario.seed.prompt);
    await live.waitForPane(settled(scenario.seed.done), 20_000);
    await live.sendText(REOPEN_NOTE.prompt);
    await live.waitForPane(settled(REOPEN_NOTE.done), 20_000);
    await live.sendText("/compact");
    await live.waitForPane((pane) => compactedSeconds(pane).length === 1 && hasEmptyComposer(pane), 20_000);
    for (const turn of scenario.turns) {
      await live.sendText(turn.prompt);
      await live.waitForPane(settled(turn.done), 20_000);
    }
    const liveText = await live.captureFullScrollback();
    const last = scenario.turns.at(-1)!.done;
    // A resize draws every row again from what the transcript kept.
    const resized: { cols: number; rows: string[][] }[] = [];
    for (const width of scenario.resizes ?? []) {
      await live.resizeWindow(width, 90);
      const text = await live.waitForStableScrollback((scrollback) => scrollback.includes(last) && hasEmptyComposer(scrollback), 20_000, 500);
      resized.push({ cols: width, rows: scenario.turns.map((turn) => reopenTurnRows(text, turn)) });
    }
    await live.sendKeys("C-o");
    await live.waitForText("esc close", 5000);
    await live.sendKeys("End");
    let page = await live.waitForPane((pane) => pane.includes(last) && pane.includes("esc close"), 5000);
    // Page up from the end until the first reopening turn's prompt shows.
    const pages = [page];
    while (!page.includes(`┃ ${scenario.turns[0]!.prompt}`) && pages.length < 40) {
      await live.sendKeys("PageUp");
      const before = page;
      page = await live.waitForPane((pane) => pane !== before, 5000);
      pages.unshift(page);
    }
    const full = pages.join("\n").replace(/\s+/g, " ");
    await live.sendKeys("C-o");
    await live.waitForComposer(5000);
    await live.sendText("/quit");
    expect(await live.waitForSessionEnd(10_000)).toBe(true);
    await live.kill();

    const resumed = await launch("--resume last");
    await resumed.waitForPane(settled(last), 20_000);
    const resumedText = await resumed.captureFullScrollback();
    await resumed.sendText("/quit");
    expect(await resumed.waitForSessionEnd(10_000)).toBe(true);
    for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
    const rows = scenario.turns.map((turn) => ({
      turn, live: reopenTurnRows(liveText, turn), resumed: reopenTurnRows(resumedText, turn),
    }));
    // The calls whose results have a stored copy, which the session names.
    const log = endedLogLines(home, onlySessionId(home)) as any[];
    const stored = scenario.turns.flatMap((turn) => turn.calls.map((call) => call.id)).filter((id) => log.some((line) =>
      line.kind === "item" && line.type === "tool_result" && line.data?.call_id === id && /^result-./.test(line.data?.artifact_ref ?? "")));
    // Each run's tape is searched here, before the root goes, in fx's writes
    // joined as well as in the file: the file has a frame header between two
    // writes.
    const neverWritten = scenario.neverWritten;
    const tapes = neverWritten
      ? stderrPaths.map((path) => neverWritten.filter((raw) => tapeHoldsText(tapePathOf(path), raw)))
      : [];
    passed = true;
    return { rows, full, resized, stored, tapes };
  } finally {
    if (!passed) {
      if (terminal) writeFileSync(join(root, "failure.scrollback.txt"), await terminal.captureFullScrollback());
      console.error(`reopened record rows evidence retained: ${root}`);
    }
    await terminal?.kill();
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
  }
}

describe.skipIf(!tmuxAvailable())("tui: saved calls reopened after a compaction", () => {
  for (const cols of [120, 40]) {
    test(`at ${cols} columns each row says what the saved call did, live and after resume, and Ctrl+O names each call with no record ID`, async () => {
      const { rows, full } = await reopenSavedCalls(cols);
      for (const { turn, live, resumed } of rows) {
        console.log(`${cols} cols, ${turn.prompt}: live ${JSON.stringify(live)} resumed ${JSON.stringify(resumed)}`);
      }
      console.log(`${cols} cols, Ctrl+O: ${JSON.stringify(full.match(/● (?:Read earlier|Read an earlier|Re-read)[^●┃]*/g))}`);
      for (const { turn, live, resumed } of rows) {
        expect(live).toHaveLength(turn.rows.length);
        live.forEach((shown, index) => expectRowFits(shown, turn.rows[index]!, cols));
        expect(resumed).toEqual(live);
        for (const line of turn.full) expect(full).toContain(line);
      }
      expect(full).not.toContain("tool call T");
      expect(full).not.toMatch(RECORD_ID);
    }, 120_000);
  }

  test("a resize draws reopened rows again after the transcript dropped their results, and Ctrl+O names each call with no record ID", async () => {
    const scenario = REOPEN_LARGE_ROWS;
    const { rows, full, resized, stored } = await reopenSavedCalls(120, scenario);
    for (const { cols, rows: shown } of resized) console.log(`resized to ${cols} cols: ${JSON.stringify(shown)}`);
    console.log(`after the resizes, Ctrl+O: ${JSON.stringify(full.match(/● (?:Read earlier|Read an earlier|Re-read)[^●┃]*/g))}`);
    // Each reopened result has a stored copy, so the transcript dropped it.
    expect(stored).toEqual(scenario.turns.flatMap((turn) => turn.calls.map((call) => call.id)));
    expect(resized.map(({ cols }) => cols)).toEqual([40, 120]);
    scenario.turns.forEach((turn, index) => {
      expect(rows[index]!.live).toEqual(turn.rows);
      expect(rows[index]!.resumed).toEqual(turn.rows);
      for (const { cols, rows: shown } of resized) {
        expect(shown[index]).toHaveLength(turn.rows.length);
        shown[index]!.forEach((row, at) => expectRowFits(row, turn.rows[at]!, cols));
      }
      for (const line of turn.full) expect(full).toContain(line);
    });
    // The fold row is cut at 40 columns and whole again at 120, so each
    // resize drew the rows again.
    expect(resized[0]!.rows[0]![0]).toEndWith("…");
    expect(resized[1]!.rows).toEqual(scenario.turns.map((turn) => turn.rows));
    expect(full).not.toContain("tool call T");
    expect(full).not.toMatch(RECORD_ID);
  }, 180_000);

  test("a reopened MCP tool whose name holds escapes shows them as text, live, in Ctrl+O and after resume, and a provider's search names its query", async () => {
    const scenario = REOPEN_HOSTILE_ROWS;
    const { rows, full, tapes } = await reopenSavedCalls(120, scenario);
    for (const { turn, live, resumed } of rows) {
      console.log(`${turn.prompt}: live ${JSON.stringify(live)} resumed ${JSON.stringify(resumed)}`);
    }
    console.log(`Ctrl+O: ${JSON.stringify(full.match(/● (?:Read earlier|Read an earlier|Re-read)[^●┃]*/g))}`);
    scenario.turns.forEach((turn, index) => {
      expect(rows[index]!.live).toEqual(turn.rows);
      expect(rows[index]!.resumed).toEqual(turn.rows);
      for (const line of turn.full) expect(full).toContain(line);
    });
    // No byte fx wrote, live with Ctrl+O or after resume, is a raw escape
    // from the names.
    expect(tapes).toHaveLength(2);
    const written = tapes.flatMap((found, run) => found.map((raw) => `run ${run + 1}: ${JSON.stringify(raw)}`));
    expect(written).toEqual([]);
    expect(full).not.toMatch(RECORD_ID);
  }, 180_000);
});

const TRANSITION_SEED_HEAD = "TRANSITION_SEED_HEAD_91c4";
const TRANSITION_OLDER_PROMPT = "TRANSITION_OLDER_PROMPT_44a2";
const TRANSITION_OLDER_REPLY = "TRANSITION_OLDER_REPLY_77e9";
const TRANSITION_SLOW_MARKER = "INTERNAL_HANDOFF_SLOW_30S";
// Strict 200 ms input-responsiveness bound over direct Bun.Terminal PTY (no
// tmux CLI fork/exec RTT, which measured 73-88 ms echo and 262-268 ms resize).
// Idle raw-PTY echo measures 2-3 ms and live /fork resize 110->124 measures
// ~5 ms, leaving ~40-80x headroom while guaranteeing a 500 ms block fails.
const TRANSITION_RESPONSE_TIMEOUT_MS = 200;
const TRANSITION_RESIZE_TIMEOUT_MS = 200;
const TRANSITION_POST_SAVE_TIMEOUT_MS = 3_000;
const TRANSITION_PTY_RESET_TIMEOUT_MS = 2_000;
const TRANSITION_PTY_RESPONSE_TIMEOUT_MS = 200;
const TRANSITION_QUIT_TIMEOUT_MS = 3_000;
const TRANSITION_CTRLC_EXIT_TIMEOUT_MS = 2_000;
const TRANSITION_SLOW_HOLD_MS = 30_000;
const TRANSITION_TEST_TIMEOUT_MS = 30_000;
const TRANSITION_INPUT_BURST_LEN = 2_500;
const TRANSITION_ANSI_RE = /\x1b\[[0-9;?<>!=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1bP[^\x1b]*\x1b\\|\x1b_[^\x1b]*\x1b\\|\x1b[@-Z\\-_]|\x1b[78]/g;
const TRANSITION_PROBE_RE = /(\x1b\[\??6n|\x1b\[0?c|\x1b\[>0?c|\x1b\[>0?q|\x1b\[\?u|\x1b\[\?(\d+)\$p|\x1b\[(\d+)\$p|\x1b\](10|11|12);\?(?:\x07|\x1b\\)|\x1b\[16t|\x1b\[18t|\x1b\[(\d+)G|\x1b\[(\d+);(\d+)H|\x1b\[H)/g;
const TRANSITION_PROMPT_VISIBLE_RE = /Out of credits|Switch to another model|I added credits|Allow|Once|Always|Deny|Run command|Pick one|1–3 choose/;
const pendingTransitionCleanups = new Set<() => Promise<void> | void>();

afterEach(async () => {
  for (const run of [...pendingTransitionCleanups]) {
    pendingTransitionCleanups.delete(run);
    try { await run(); } catch {}
  }
});

function anySessionLogContains(home: string, needle: string): boolean {
  const v2 = join(home, ".fx", "sessions", "v2");
  if (!existsSync(v2)) return false;
  for (const entry of readdirSync(v2)) {
    const logPath = join(v2, entry, "log.jsonl");
    if (existsSync(logPath) && readFileSync(logPath, "utf8").includes(needle)) return true;
  }
  return false;
}

function assertDistinctSessionHasMarker(home: string, origSessionId: string, marker: string, label: string) {
  const ids = savedSessionIds(home);
  const others = ids.filter((id) => id !== origSessionId);
  expect(others.length, `${label}: expected a new session distinct from ${origSessionId}; ids=${JSON.stringify(ids)}`).toBeGreaterThanOrEqual(1);
  const origLog = readFileSync(join(sessionDir(home, origSessionId), "log.jsonl"), "utf8");
  expect(origLog, `${label}: original session ${origSessionId} unexpectedly received ${marker}`).not.toContain(marker);
  const hit = others.find((id) => readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8").includes(marker));
  expect(hit, `${label}: no new session recorded ${marker}; others=${JSON.stringify(others)}`).toBeDefined();
  return hit!;
}

async function waitForPredicate(predicate: () => boolean, timeoutMs: number, intervalMs = 1): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() >= deadline) return false;
    await Bun.sleep(intervalMs);
  }
  return true;
}

function stripTransitionAnsi(text: string): string {
  return text.replace(TRANSITION_ANSI_RE, "");
}

function crashReportPath(home: string): string {
  return join(home, ".fx", "diagnostics", "last-crash.jsonl");
}

function createCancellableHeldText() {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  let closed = false;
  let cancelled = false;
  let pendingText: string | null = null;
  let timer: ReturnType<typeof setInterval> | null = null;
  let response: Response | null = null;

  const stopTimer = () => {
    if (timer) clearInterval(timer);
    timer = null;
  };
  const close = () => {
    if (closed) return;
    closed = true;
    stopTimer();
    try { controller?.close(); } catch {}
  };
  const enqueue = (chunk: string) => {
    if (closed || !controller) return;
    try {
      controller.enqueue(encoder.encode(chunk));
    } catch {
      cancelled = true;
      close();
    }
  };
  const release = (text: string) => {
    if (closed) return;
    if (!controller) {
      pendingText = text;
      return;
    }
    stopTimer();
    enqueue(
      sseData({ type: "text-delta", id: "summary_2", delta: text }) +
      sseData({
        type: "finish",
        finishReason: { unified: "stop", raw: "stop" },
        usage: { inputTokens: { total: 40 }, outputTokens: { total: 20 } },
      }) +
      "data: [DONE]\n\n",
    );
    close();
  };
  const buildResponse = () => new Response(
    new ReadableStream<Uint8Array>({
      start(c) {
        controller = c;
        if (closed) {
          c.close();
          return;
        }
        enqueue(": hold\n\n");
        if (!closed) timer = setInterval(() => enqueue(": hold\n\n"), 50);
        if (pendingText !== null) release(pendingText);
      },
      cancel() {
        cancelled = true;
        closed = true;
        stopTimer();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
  return {
    get response() {
      response ??= buildResponse();
      return response;
    },
    isCancelled: () => cancelled,
    release,
    dispose: close,
  };
}

function transitionLoopbackEnv(
  home: string,
  gateway: { baseUrl: string; chatUrl: string },
  model: string,
): Record<string, string> {
  return {
    HOME: home,
    FX_HOME: join(home, ".fx"),
    AI_GATEWAY_API_KEY: "synthetic-transition-key",
    FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
  };
}

async function seedTransitionSession(opts: {
  workspace: string;
  env: Record<string, string>;
  args: string[];
}) {
  const child = bunSpawnFx(["ask", "--json", "--auto", ...opts.args], {
    cwd: opts.workspace,
    env: opts.env,
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const timer = setTimeout(() => child.kill("SIGKILL"), 20_000);
  try {
    const [code, stdout, stderr] = await Promise.all([
      child.exited,
      new Response(child.stdout).text(),
      new Response(child.stderr).text(),
    ]);
    if (code !== 0) {
      throw new Error(`seed ask exited ${code}: stderr=${stderr} stdout=${stdout}`);
    }
    return JSON.parse(stdout) as { session_id: string };
  } finally {
    clearTimeout(timer);
  }
}

async function withCompactionTransitionHarness(opts: {
  holdSecondSummary: boolean;
  seedOlderSession?: boolean;
}) {
  const root = createIsolatedTestHome();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes for session transition\n");
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({
    model: FAKE_GATEWAY_MODEL,
    auto_upgrade: false,
  }));

  const summary2 = createCancellableHeldText();
  let summary2StartedAt: number | null = null;
  let phase: "seed-older" | "seed-main" | "live" = opts.seedOlderSession ? "seed-older" : "seed-main";
  let seedStep = 0;
  let summaries = 0;
  const gateway = startDynamicFakeGateway((raw) => {
    const req = JSON.parse(raw) as { toolChoice?: { type?: string }; tools?: unknown[] };
    const isSummary = phase === "live" && req.toolChoice?.type === "none" && (req.tools?.length ?? 0) === 0;
    if (isSummary) {
      summaries += 1;
      if (opts.holdSecondSummary && summaries === 2) {
        summary2StartedAt = Date.now();
        return summary2.response;
      }
      return fakeGatewayFinalText(HANDOFF);
    }
    if (phase === "seed-older") {
      return fakeGatewayFinalText(TRANSITION_OLDER_REPLY);
    }
    if (phase === "seed-main") {
      seedStep += 1;
      if (seedStep === 1) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "seed-read-1", toolName: "read_file", input: { path: "seed-notes.txt" } },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
            usage: { inputTokens: { total: 12_000 }, outputTokens: { total: 50 } },
          },
        ]);
      }
      const reply = `${seedStep === 2 ? TRANSITION_SEED_HEAD : `TRANSITION_SEED_${seedStep}`} ${"detail ".repeat(60)}`;
      return fakeGatewaySse([
        { type: "text-delta", id: `seed_${seedStep}`, delta: reply },
        {
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 13_000 }, outputTokens: { total: 80 } },
        },
      ]);
    }
    const pingMatch = /PING_TRANSITION_[A-Z0-9_]+/.exec(raw);
    if (pingMatch) {
      return fakeGatewayFinalText(pingMatch[0].replace("PING_", "PONG_"));
    }
    return fakeGatewayFinalText("LIVE_OK");
  }, {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 24_000, max_tokens: 2_048 }],
  });

  const tracePath = join(root, "trace.log");
  const baseEnv: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    TERM: "xterm-256color",
    TMPDIR: root,
    ...transitionLoopbackEnv(home, gateway, FAKE_GATEWAY_MODEL),
  };
  const pty = createTransitionTerminal(110, 32);
  let proc: ReturnType<typeof bunSpawnFx> | null = null;

  let cleaned = false;
  async function cleanup() {
    if (cleaned) return;
    cleaned = true;
    pendingTransitionCleanups.delete(cleanup);
    summary2.dispose();
    if (proc && proc.exitCode === null) {
      try { process.kill(proc.pid, "SIGKILL"); } catch {}
      await proc.exited;
    }
    pty.close();
    gateway.stop();
    cleanupIsolatedTestHome(root);
  }
  pendingTransitionCleanups.add(cleanup);

  try {
    let olderSessionId: string | null = null;
    if (opts.seedOlderSession) {
      const older = await seedTransitionSession({
        workspace,
        env: baseEnv,
        args: [TRANSITION_OLDER_PROMPT],
      });
      olderSessionId = older.session_id;
      phase = "seed-main";
    }
    let sessionId = "";
    for (let turn = 1; turn <= 4; turn += 1) {
      const seeded = await seedTransitionSession({
        workspace,
        env: baseEnv,
        args: [
          ...(sessionId ? ["--resume", sessionId] : []),
          `topic ${turn} ${"alpha ".repeat(30)}`,
        ],
      });
      sessionId = seeded.session_id;
    }
    expect(sessionId).toBeTruthy();
    const eventsPath = join(sessionDir(home, sessionId), "log.jsonl");
    expect(checkpoints(readFileSync(eventsPath))).toBe(0);

    phase = "live";
    // Launch through the allowlisted bunSpawnFx door with a direct Bun.Terminal
    // PTY (no tmux CLI fork/exec RTT, so <= 200 ms checks are exact).
    proc = bunSpawnFx(["--resume", sessionId], {
      cwd: workspace,
      env: { ...baseEnv, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input,session,worker,interrupt,context_compaction" },
      terminal: pty.terminal,
    });
    const child = proc;
    const isAlive = () => child.exitCode === null;
    expect(await waitForPredicate(() => pty.plain().includes("TRANSITION_SEED_") || !isAlive(), 15_000, 10)).toBe(true);
    const readyOff = pty.output().length;
    pty.write("READY_HANDSHAKE");
    expect(await waitForPredicate(() => pty.plain(readyOff).includes("READY_HANDSHAKE") || !isAlive(), 5_000, 1)).toBe(true);
    const clearOff = pty.output().length;
    pty.write("\x15");
    await waitForPredicate(() => pty.output().length > clearOff || !isAlive(), 1_000, 1);

    async function quitCleanly(label = "quitCleanly") {
      const quitOff = pty.output().length;
      pty.write("\x15/quit\r");
      const exited = await waitForPredicate(() => child.exitCode !== null, TRANSITION_QUIT_TIMEOUT_MS, 5);
      if (!exited) {
        const traceTail = existsSync(tracePath) ? readFileSync(tracePath, "utf8").slice(-1600) : "";
        expect(
          exited,
          `${label}: fx did not exit on /quit; exitCode=${child.exitCode} summaries=${summaries} cancelled=${summary2.isCancelled()} checkpoints=${checkpoints(readFileSync(eventsPath))} reqs=${gateway.requests.length} quitTail=${JSON.stringify(pty.plain(quitOff).slice(-240))} plainTail=${JSON.stringify(pty.plain().slice(-320))} traceTail=${JSON.stringify(traceTail)}`,
        ).toBe(true);
      }
      expect(child.exitCode).toBe(0);
      expect(pty.plain()).not.toMatch(/panic:|Segmentation fault/);
      expect(existsSync(crashReportPath(home))).toBe(false);
    }

    return {
      home,
      workspace,
      stderrPath,
      sessionId,
      olderSessionId,
      eventsPath,
      pty,
      proc: child,
      isAlive,
      gateway,
      summary2,
      summary2StartedAt: () => summary2StartedAt,
      summaries: () => summaries,
      originalCheckpoints: () => checkpoints(readFileSync(eventsPath)),
      quitCleanly,
      cleanup,
    };
  } catch (err) {
    await cleanup();
    throw err;
  }
}

type CompactionHarness = Awaited<ReturnType<typeof withCompactionTransitionHarness>>;

function compactionDiag(h: CompactionHarness, fromOffset: number): string {
  const tail = h.pty.plain(fromOffset).slice(-240);
  return `summaries=${h.summaries()} cancelled=${h.summary2.isCancelled()} checkpoints=${h.originalCheckpoints()} exitCode=${h.proc.exitCode} bytes=${h.pty.output().length - fromOffset} tail=${JSON.stringify(tail)}`;
}

async function verifyComposerEchoes(
  h: CompactionHarness,
  token: string,
  label: string,
  timeoutMs = TRANSITION_RESPONSE_TIMEOUT_MS,
) {
  const off = h.pty.output().length;
  const started = performance.now();
  h.pty.write(token);
  const echoed = await waitForPredicate(() => h.pty.plain(off).includes(token), timeoutMs, 1);
  const elapsed = Math.round(performance.now() - started);
  expect(
    echoed,
    `${label}: composer did not echo ${token} within ${timeoutMs}ms (elapsed=${elapsed}ms); ${compactionDiag(h, off)}`,
  ).toBe(true);
  const clearOff = h.pty.output().length;
  h.pty.write("\x15");
  await waitForPredicate(() => h.pty.output().length > clearOff || !h.isAlive(), 500, 1);
}

async function startHeldCompaction(h: CompactionHarness) {
  const off = h.pty.output().length;
  h.pty.write("/compact\r");
  await until(() => h.summaries() === 2, "second compaction summary request", 10_000);
  expect(await waitForPredicate(() => ACTIVITY.test(h.pty.plain(off)), 5_000, 5)).toBe(true);
  return off;
}

async function verifyResponsiveAndReleaseIfDeferred(
  h: CompactionHarness,
  opts: {
    label: string;
    cmdOffset: number;
    settledPredicate: (plain: string) => boolean;
    allowResizeProbe: boolean;
    releaseIfOpen?: boolean;
    waitBeyondOpening?: boolean;
  },
) {
  const acceptStart = performance.now();
  const accepted = await waitForPredicate(
    () => {
      if (h.summary2.isCancelled()) return true;
      const plain = h.pty.plain(opts.cmdOffset);
      if (opts.waitBeyondOpening) {
        return opts.settledPredicate(plain);
      }
      return plain.length > 0;
    },
    TRANSITION_RESPONSE_TIMEOUT_MS,
    1,
  );
  const openingVisible = opts.waitBeyondOpening && h.pty.plain(opts.cmdOffset).includes("Opening…");
  expect(
    accepted || openingVisible,
    `${opts.label}: command not accepted within ${TRANSITION_RESPONSE_TIMEOUT_MS}ms (elapsed=${Math.round(performance.now() - acceptStart)}ms); ${compactionDiag(h, opts.cmdOffset)}`,
  ).toBe(true);

  // Always run an active <= 200 ms UI responsiveness probe, even when summary2
  // already cancelled, so a synchronous 500 ms save freeze cannot pass.
  if (!opts.settledPredicate(h.pty.plain(opts.cmdOffset))) {
    if (opts.allowResizeProbe) {
      const resizeOff = h.pty.output().length;
      const resizeStart = performance.now();
      h.pty.resize(124, 32, h.proc.pid);
      const wideRule = "─".repeat(124);
      const resized = await waitForPredicate(
        () => h.pty.plain(resizeOff).includes(wideRule) || opts.settledPredicate(h.pty.plain(opts.cmdOffset)),
        TRANSITION_RESIZE_TIMEOUT_MS,
        1,
      );
      expect(
        resized,
        `${opts.label}: UI froze on resize 110->124 within ${TRANSITION_RESIZE_TIMEOUT_MS}ms (elapsed=${Math.round(performance.now() - resizeStart)}ms); ${compactionDiag(h, resizeOff)}`,
      ).toBe(true);
    } else {
      const probeOff = h.pty.output().length;
      const probeStart = performance.now();
      h.pty.write("ALIVE_PROBE");
      const probed = await waitForPredicate(
        () => h.pty.plain(probeOff).includes("ALIVE_PROBE") || opts.settledPredicate(h.pty.plain(opts.cmdOffset)),
        TRANSITION_RESPONSE_TIMEOUT_MS,
        1,
      );
      expect(
        probed,
        `${opts.label}: UI froze on ALIVE_PROBE within ${TRANSITION_RESPONSE_TIMEOUT_MS}ms (elapsed=${Math.round(performance.now() - probeStart)}ms); ${compactionDiag(h, probeOff)}`,
      ).toBe(true);
      if (h.pty.plain(probeOff).includes("ALIVE_PROBE")) {
        h.pty.write("\x15");
      } else {
        await verifyComposerEchoes(h, "ALIVE_PROBE_2", opts.label);
      }
    }
  } else {
    await verifyComposerEchoes(h, "ALIVE_PROBE_2", opts.label);
  }

  if ((opts.releaseIfOpen ?? true) && !h.summary2.isCancelled()) {
    h.summary2.release(HANDOFF);
  }
}

describe.skipIf(typeof Bun.Terminal !== "function")("tui: session transition stays responsive", () => {
  test("session transition stays responsive: control idle /new, /fork resize, and uninterrupted /compact", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: false });
    try {
      // Confirm idle raw-PTY echo and /fork widen resize stay comfortably under 200 ms.
      await verifyComposerEchoes(h, "IDLE_ECHO_PROBE", "idle echo");
      const forkOff = h.pty.output().length;
      h.pty.write("/fork\r");
      expect(await waitForPredicate(() => h.pty.plain(forkOff).includes("enter fork"), 3_000, 5)).toBe(true);
      const resizeOff = h.pty.output().length;
      const resizeStart = performance.now();
      h.pty.resize(124, 32, h.proc.pid);
      expect(
        await waitForPredicate(() => h.pty.plain(resizeOff).includes("─".repeat(124)), TRANSITION_RESIZE_TIMEOUT_MS, 1),
        `idle /fork resize 110->124 exceeded ${TRANSITION_RESIZE_TIMEOUT_MS}ms (elapsed=${Math.round(performance.now() - resizeStart)}ms)`,
      ).toBe(true);
      const escOff = h.pty.output().length;
      h.pty.write("\x1b");
      // Wait for the footer status line to return so the Esc sequence has fully
      // closed /fork and cannot pair with the next letter as Meta+<key>.
      expect(await waitForPredicate(() => h.pty.plain(escOff).includes("auto ·"), 2_000, 5)).toBe(true);
      await verifyComposerEchoes(h, "AFTER_FORK_ESC", "after /fork Esc");

      const compactOff = h.pty.output().length;
      h.pty.write("/compact\r");
      expect(
        await waitForPredicate(() => compactedSeconds(h.pty.plain(compactOff)).length >= 1 && h.originalCheckpoints() === 1, 10_000, 10),
        `uninterrupted /compact did not finish; ${compactionDiag(h, compactOff)}`,
      ).toBe(true);
      expect(h.summaries()).toBe(2);

      const newOff = h.pty.output().length;
      h.pty.write("/new\r");
      expect(
        await waitForPredicate(() => h.pty.plain(newOff).includes("Run /help for commands"), TRANSITION_POST_SAVE_TIMEOUT_MS, 5),
        `idle /new did not reset; ${compactionDiag(h, newOff)}`,
      ).toBe(true);
      await verifyComposerEchoes(h, "AFTER_IDLE_NEW", "after idle /new");

      const pingOff = h.pty.output().length;
      h.pty.write("PING_TRANSITION_IDLE\r");
      expect(await waitForPredicate(() => h.pty.plain(pingOff).includes("PONG_TRANSITION_IDLE"), 10_000, 10)).toBe(true);
      const pingReq = h.gateway.requests.findLast((r) => r.body.includes("PING_TRANSITION_IDLE"));
      expect(pingReq).toBeDefined();
      expect(pingReq!.body).not.toContain("INTERNAL_HANDOFF_4e12");
      expect(pingReq!.body).not.toContain(TRANSITION_SEED_HEAD);
      assertDistinctSessionHasMarker(h.home, h.sessionId, "PING_TRANSITION_IDLE", "idle /new");
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: control Esc during compaction follow-up saves summary", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const escOff = h.pty.output().length;
      h.pty.write("\x1b");
      await waitForPredicate(
        () => h.summary2.isCancelled() || /esc again|esc esc/i.test(h.pty.plain(escOff)),
        2_000,
        5,
      );
      if (!h.summary2.isCancelled()) {
        h.pty.write("\x1b");
      }
      await until(() => h.summary2.isCancelled(), "Esc cancels follow-up summary without release", TRANSITION_POST_SAVE_TIMEOUT_MS);
      await until(() => h.originalCheckpoints() === 1, "saved summary after Esc", TRANSITION_POST_SAVE_TIMEOUT_MS);
      expect(h.summaries()).toBe(2);
      await verifyComposerEchoes(h, "AFTER_ESC_PROBE", "after Esc");

      const pingOff = h.pty.output().length;
      h.pty.write("PING_TRANSITION_ESC\r");
      expect(await waitForPredicate(() => h.pty.plain(pingOff).includes("PONG_TRANSITION_ESC"), 10_000, 10)).toBe(true);
      const pingReq = h.gateway.requests.findLast((r) => r.body.includes("PING_TRANSITION_ESC"));
      expect(pingReq!.body).toContain("INTERNAL_HANDOFF_4e12");
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  for (const cmd of ["/new", "/clear", "/reset"] as const) {
    const tag = cmd.slice(1).toUpperCase();
    test(`session transition stays responsive: ${cmd} during compaction follow-up saves summary and resets`, async () => {
      const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
      try {
        await startHeldCompaction(h);
        const cmdOffset = h.pty.output().length;
        const isSettled = (plain: string) => plain.includes("Run /help for commands");
        h.pty.write(`${cmd}\r`);
        await verifyResponsiveAndReleaseIfDeferred(h, {
          label: cmd,
          cmdOffset,
          settledPredicate: isSettled,
          allowResizeProbe: false,
        });

        const settled = await waitForPredicate(() => isSettled(h.pty.plain(cmdOffset)), TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
        expect(settled, `${cmd} did not settle within ${TRANSITION_POST_SAVE_TIMEOUT_MS}ms; ${compactionDiag(h, cmdOffset)}`).toBe(true);
        const saved = await waitForPredicate(() => h.originalCheckpoints() === 1, TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
        expect(saved, `${cmd}: finished compaction checkpoint dropped`).toBe(true);
        expect(h.summaries()).toBe(2);

        h.pty.write("\x15");
        await verifyComposerEchoes(h, `POST_${tag}`, cmd);
        const pingToken = `PING_TRANSITION_${tag}`;
        const pingOff = h.pty.output().length;
        h.pty.write(`${pingToken}\r`);
        expect(await waitForPredicate(() => h.pty.plain(pingOff).includes(`PONG_TRANSITION_${tag}`), 10_000, 10)).toBe(true);
        const pingReq = h.gateway.requests.findLast((r) => r.body.includes(pingToken));
        expect(pingReq).toBeDefined();
        expect(pingReq!.body).not.toContain("INTERNAL_HANDOFF_4e12");
        expect(pingReq!.body).not.toContain(TRANSITION_SEED_HEAD);
        assertDistinctSessionHasMarker(h.home, h.sessionId, pingToken, cmd);
        await h.quitCleanly();
      } finally {
        await h.cleanup();
      }
    }, TRANSITION_TEST_TIMEOUT_MS);
  }



  test("session transition stays responsive: /fork during compaction follow-up saves summary and forks", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const forkOff = h.pty.output().length;
      h.pty.write("/fork\r");
      expect(await waitForPredicate(() => h.pty.plain(forkOff).includes("enter fork"), 3_000, 5)).toBe(true);

      const cmdOffset = h.pty.output().length;
      const isSettled = (plain: string) => /Forked|Run \/help for commands|TRANSITION_SEED_5/.test(plain);
      h.pty.write("\r");
      await verifyResponsiveAndReleaseIfDeferred(h, {
        label: "/fork",
        cmdOffset,
        settledPredicate: isSettled,
        allowResizeProbe: true,
      });

      const saved = await waitForPredicate(() => h.originalCheckpoints() === 1, TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
      expect(saved, "/fork: finished compaction checkpoint dropped").toBe(true);
      expect(h.summaries()).toBe(2);

      expect(await waitForPredicate(() => isSettled(h.pty.plain(cmdOffset)), TRANSITION_POST_SAVE_TIMEOUT_MS, 5), `/fork did not settle; ${compactionDiag(h, cmdOffset)}`).toBe(true);
      await verifyComposerEchoes(h, "ALIVE_PROBE_FORK", "/fork");
      const pingOff = h.pty.output().length;
      h.pty.write("PING_TRANSITION_FORK\r");
      expect(await waitForPredicate(() => h.pty.plain(pingOff).includes("PONG_TRANSITION_FORK"), 10_000, 10)).toBe(true);
      const pingReq = h.gateway.requests.findLast((r) => r.body.includes("PING_TRANSITION_FORK"));
      expect(pingReq).toBeDefined();
      expect(
        pingReq!.body.includes("INTERNAL_HANDOFF_4e12") || pingReq!.body.includes("TRANSITION_SEED_5"),
        "/fork target lost pre-fork context",
      ).toBe(true);
      assertDistinctSessionHasMarker(h.home, h.sessionId, "PING_TRANSITION_FORK", "/fork");
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: /resume during compaction follow-up saves summary and switches", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true, seedOlderSession: true });
    try {
      await startHeldCompaction(h);
      const resOff = h.pty.output().length;
      h.pty.write("/resume\r");
      expect(await waitForPredicate(() => h.pty.plain(resOff).includes(TRANSITION_OLDER_PROMPT), 3_000, 5)).toBe(true);

      const cmdOffset = h.pty.output().length;
      const isSettled = (plain: string) => plain.includes(TRANSITION_OLDER_REPLY);
      h.pty.write("\r");
      await verifyResponsiveAndReleaseIfDeferred(h, {
        label: "/resume",
        cmdOffset,
        settledPredicate: isSettled,
        allowResizeProbe: true,
        waitBeyondOpening: true,
      });

      const settled = await waitForPredicate(() => isSettled(h.pty.plain(cmdOffset)), TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
      expect(settled, `/resume did not settle within ${TRANSITION_POST_SAVE_TIMEOUT_MS}ms; ${compactionDiag(h, cmdOffset)}`).toBe(true);
      const saved = await waitForPredicate(() => h.originalCheckpoints() === 1, TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
      expect(saved, "/resume: finished compaction checkpoint dropped").toBe(true);
      expect(h.summaries()).toBe(2);

      await verifyComposerEchoes(h, "ALIVE_PROBE_RESUME", "/resume");
      const pingOff = h.pty.output().length;
      h.pty.write("PING_TRANSITION_RESUME\r");
      expect(await waitForPredicate(() => h.pty.plain(pingOff).includes("PONG_TRANSITION_RESUME"), 10_000, 10)).toBe(true);
      const pingReq = h.gateway.requests.findLast((r) => r.body.includes("PING_TRANSITION_RESUME"));
      expect(pingReq?.body).toContain(TRANSITION_OLDER_REPLY);
      expect(h.olderSessionId).toBeTruthy();
      expect(readFileSync(join(sessionDir(h.home, h.olderSessionId!), "log.jsonl"), "utf8")).toContain("PING_TRANSITION_RESUME");
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  for (const kind of ["fork", "resume"] as const) {
    test(`session transition stays responsive: Esc while /${kind} waits on compaction follow-up stays responsive`, async () => {
      const h = await withCompactionTransitionHarness({ holdSecondSummary: true, seedOlderSession: kind === "resume" });
      try {
        await startHeldCompaction(h);
        const menuOff = h.pty.output().length;
        h.pty.write(`/${kind}\r`);
        expect(await waitForPredicate(
          () => h.pty.plain(menuOff).includes(kind === "fork" ? "enter fork" : TRANSITION_OLDER_PROMPT),
          3_000,
          5,
        )).toBe(true);
        const cmdOff = h.pty.output().length;
        const settledRe = kind === "fork" ? /Forked|Run \/help for commands|TRANSITION_SEED_5/ : new RegExp(TRANSITION_OLDER_REPLY);
        h.pty.write("\r");
        expect(await waitForPredicate(
          () => h.summary2.isCancelled() || h.pty.plain(cmdOff).length > 0,
          TRANSITION_RESPONSE_TIMEOUT_MS,
          1,
        ), `/${kind} before Esc not accepted within ${TRANSITION_RESPONSE_TIMEOUT_MS}ms; ${compactionDiag(h, cmdOff)}`).toBe(true);
        const escOff = h.pty.output().length;
        const escStart = performance.now();
        h.pty.write("\x1b");
        await waitForPredicate(
          () => /esc again|esc esc|Session change cancelled/i.test(h.pty.plain(escOff)) ||
            (settledRe.test(h.pty.plain(cmdOff)) && performance.now() - escStart >= 45) ||
            !h.isAlive(),
          TRANSITION_RESPONSE_TIMEOUT_MS,
          1,
        );
        if (performance.now() - escStart < 45) {
          await waitForPredicate(() => performance.now() - escStart >= 45 || !h.isAlive(), 100, 1);
        }
        // If /resume was cancelled back to the picker (either while deferred or
        // while still opening, which prints no "Session change cancelled"
        // notice), Esc once more closes the picker to the composer. Ctrl+U
        // flushes any pending bare Esc so back-to-back Esc cannot coalesce.
        if (kind === "resume" && !settledRe.test(h.pty.plain(cmdOff))) {
          h.pty.write("\x15\x1b\x15");
        }
        const probeOff = h.pty.output().length;
        const probeStart = performance.now();
        h.pty.write("KZ_ESC_OK");
        expect(
          await waitForPredicate(
            () => h.pty.plain(probeOff).includes("KZ_ESC_OK") || settledRe.test(h.pty.plain(cmdOff)),
            TRANSITION_RESPONSE_TIMEOUT_MS,
            1,
          ),
          `/${kind} Esc: UI froze within ${TRANSITION_RESPONSE_TIMEOUT_MS}ms (elapsed=${Math.round(performance.now() - probeStart)}ms); ${compactionDiag(h, probeOff)}`,
        ).toBe(true);
        if (!h.summary2.isCancelled()) h.summary2.release(HANDOFF);
        await h.quitCleanly();
      } finally {
        await h.cleanup();
      }
    }, TRANSITION_TEST_TIMEOUT_MS);
  }

  test("session transition stays responsive: /fork during compaction keeps chosen target across arrows and typing", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const forkOff = h.pty.output().length;
      h.pty.write("/fork\r");
      expect(await waitForPredicate(() => h.pty.plain(forkOff).includes("enter fork"), 3_000, 5)).toBe(true);
      // Select the newest prompt row (topic 4), then submit and immediately send
      // two Up arrows + typing while waiting so the fork neither shifts to topic 2 nor drops.
      h.pty.write("\x1b[A");
      const cmdOffset = h.pty.output().length;
      const isSettled = (_plain: string) => savedSessionIds(h.home).length >= 2;
      h.pty.write("\r\x1b[A\x1b[AMIDWAIT_NO_DROP");
      await verifyResponsiveAndReleaseIfDeferred(h, {
        label: "/fork (mid-wait arrows+typing)",
        cmdOffset,
        settledPredicate: isSettled,
        allowResizeProbe: true,
      });

      const forked = await waitForPredicate(() => savedSessionIds(h.home).length >= 2, TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
      expect(forked, `/fork dropped by mid-wait arrows/typing; ${compactionDiag(h, cmdOffset)}`).toBe(true);
      expect(await waitForPredicate(() => h.pty.plain(cmdOffset).includes("topic 4"), TRANSITION_POST_SAVE_TIMEOUT_MS, 5), `/fork shifted away from topic 4; ${compactionDiag(h, cmdOffset)}`).toBe(true);

      h.pty.write("\x15");
      await verifyComposerEchoes(h, "ALIVE_FORK_TARGET", "/fork target");
      const pingOff = h.pty.output().length;
      h.pty.write("PING_TRANSITION_FORK_TARGET\r");
      expect(await waitForPredicate(() => h.pty.plain(pingOff).includes("PONG_TRANSITION_FORK_TARGET"), 10_000, 10)).toBe(true);
      const forkId = assertDistinctSessionHasMarker(h.home, h.sessionId, "PING_TRANSITION_FORK_TARGET", "/fork target");
      const forkLog = readFileSync(join(sessionDir(h.home, forkId), "log.jsonl"), "utf8");
      expect(forkLog, "/fork shifted before topic 3").toContain("topic 3");
      expect(forkLog, "/fork did not fork before topic 4").not.toContain("topic 4");
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: fixed-seed fuzz (seed=70092027, 20 rounds) /fork and /resume during compaction follow-up", async () => {
    let state = 70092027 >>> 0;
    const nextU32 = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const compactionRounds = 20;
    let completedRounds = 0;

    // 20 randomized compaction follow-up rounds covering /fork (as-it-stands & before-prompt),
    // /resume, arrows+typing during deferred fork, coalescing, Esc, single/double Ctrl+C,
    // and resize-before-vs-after action (both pickers require !stream.active, so compaction is
    // the active-worker state that admits /fork and /resume).
    for (let round = 0; round < compactionRounds; round += 1) {
      const kind = round === 0 ? "fork" : round === 1 ? "resume" : (nextU32() % 2 === 0 ? "fork" : "resume");
      const action = round === 0 ? 3 : round === compactionRounds - 1 ? 2 : nextU32() % 5; // 0: settle, 1: Esc, 2: Ctrl+C exit, 3: arrows+typing/coalesce, 4: single Ctrl+C
      const beforePrompt = kind === "fork" && (action === 3 || (nextU32() % 2) === 0);
      const upCount = 1 + (nextU32() % 2);
      const resizeFirst = (nextU32() % 3) === 0;
      const h = await withCompactionTransitionHarness({ holdSecondSummary: true, seedOlderSession: kind === "resume" });
      try {
        await startHeldCompaction(h);
        const menuOff = h.pty.output().length;
        h.pty.write(`/${kind}\r`);
        expect(await waitForPredicate(
          () => h.pty.plain(menuOff).includes(kind === "fork" ? "enter fork" : TRANSITION_OLDER_PROMPT),
          3_000,
          5,
        ), `fuzz comp round=${round} /${kind}: menu did not open`).toBe(true);
        if (beforePrompt) h.pty.write("\x1b[A".repeat(upCount));
        const cmdOff = h.pty.output().length;
        const settledRe = kind === "fork" ? /Forked|Run \/help for commands|TRANSITION_SEED_5|session with:\s*fx --resume/ : new RegExp(TRANSITION_OLDER_REPLY);
        const resizeOff = h.pty.output().length;
        const wideRule = "─".repeat(124);
        if (resizeFirst) {
          h.pty.write("\r");
          h.pty.resize(124, 32, h.proc.pid);
        }
        const prefix = resizeFirst ? "" : "\r";
        if (action === 1) h.pty.write(`${prefix}\x1b`);
        else if (action === 2) h.pty.write(`${prefix}\x03\x03`);
        else if (action === 3) h.pty.write(kind === "fork" ? `${prefix}\x1b[A\x1b[AMW${round}` : `${prefix}/new\r`);
        else if (action === 4) h.pty.write(`${prefix}\x03`);
        else if (!resizeFirst) h.pty.write("\r");
        if (!resizeFirst) h.pty.resize(124, 32, h.proc.pid);
        const alive = await waitForPredicate(
          () => !h.isAlive() || h.pty.plain(resizeOff).includes(wideRule) || settledRe.test(h.pty.plain(cmdOff)),
          TRANSITION_RESIZE_TIMEOUT_MS,
          1,
        );
        expect(alive, `fuzz comp round=${round} /${kind} action=${action}: UI froze > ${TRANSITION_RESIZE_TIMEOUT_MS}ms; ${compactionDiag(h, cmdOff)}`).toBe(true);
        expect(h.pty.plain()).not.toMatch(/panic:|Segmentation fault/);
        expect(existsSync(crashReportPath(h.home))).toBe(false);
        if (!h.summary2.isCancelled()) h.summary2.release(HANDOFF);
        if (kind === "fork" && action === 3) {
          expect(await waitForPredicate(() => savedSessionIds(h.home).length >= 2, TRANSITION_POST_SAVE_TIMEOUT_MS, 5), `fuzz comp round=${round} /fork: dropped by mid-wait arrows/typing`).toBe(true);
        }
        if (h.isAlive()) {
          // Separate each Esc with Ctrl+U (replayed after bare Esc) so a stalled
          // read cannot coalesce \x1b\x1b\x15 after action=1. /resume needs two
          // Escs because the first drops an in-flight or deferred open while
          // keeping the session picker open, and the second closes the picker.
          h.pty.write(kind === "resume" ? "\x15\x1b\x15\x1b" : "\x15\x1b");
          await h.quitCleanly(`fuzz comp round=${round} /${kind} action=${action} beforePrompt=${beforePrompt} upCount=${upCount} resizeFirst=${resizeFirst}`);
        } else {
          expect(h.proc.exitCode).toBe(0);
        }
        completedRounds += 1;
      } finally {
        await h.cleanup();
      }
    }
    expect(completedRounds, `expected all ${compactionRounds} fuzz rounds to complete`).toBe(compactionRounds);
  }, 90_000);

  test("session transition stays responsive: /new cancels 30s summary follow-up, keeps saved summary, and opens new chat", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const startedAt = h.summary2StartedAt();
      expect(startedAt).not.toBeNull();

      const cmdOffset = h.pty.output().length;
      const isSettled = (plain: string) => plain.includes("Run /help for commands");
      h.pty.write("/new\r");
      // Design (b): UI stays responsive <= 200 ms, cancels the unfinished 30 s
      // follow-up summary2 without releasing it, saves finished summary1, and opens a new chat.
      await verifyResponsiveAndReleaseIfDeferred(h, {
        label: "/new (30s hold)",
        cmdOffset,
        settledPredicate: isSettled,
        allowResizeProbe: false,
        releaseIfOpen: false,
      });

      const opened = await waitForPredicate(() => isSettled(h.pty.plain(cmdOffset)), TRANSITION_POST_SAVE_TIMEOUT_MS, 5);
      expect(opened, `/new did not open new chat within ${TRANSITION_POST_SAVE_TIMEOUT_MS}ms while summary2 held; ${compactionDiag(h, cmdOffset)}`).toBe(true);
      expect(Date.now() - startedAt!, "/new waited for the 30s summary hold instead of cancelling follow-up").toBeLessThan(TRANSITION_SLOW_HOLD_MS);
      expect(await waitForPredicate(() => h.summary2.isCancelled(), TRANSITION_POST_SAVE_TIMEOUT_MS, 5), "summary2 was not cancelled by /new").toBe(true);

      const saved = await waitForPredicate(
        () => h.originalCheckpoints() === 1 && readFileSync(h.eventsPath, "utf8").includes("INTERNAL_HANDOFF_4e12"),
        TRANSITION_POST_SAVE_TIMEOUT_MS,
        5,
      );
      expect(saved, "old session did not save finished summary1 after cancelling summary2").toBe(true);
      expect(readFileSync(h.eventsPath, "utf8")).not.toContain(TRANSITION_SLOW_MARKER);

      h.pty.write("\x15");
      await verifyComposerEchoes(h, "ALIVE_SLOW30", "/new (30s hold)");
      const pingOff = h.pty.output().length;
      h.pty.write("PING_TRANSITION_SLOW30\r");
      expect(await waitForPredicate(() => h.pty.plain(pingOff).includes("PONG_TRANSITION_SLOW30"), 10_000, 10)).toBe(true);
      const pingReq = h.gateway.requests.findLast((r) => r.body.includes("PING_TRANSITION_SLOW30"));
      expect(pingReq).toBeDefined();
      expect(pingReq!.body).not.toContain("INTERNAL_HANDOFF_4e12");
      expect(pingReq!.body).not.toContain(TRANSITION_SEED_HEAD);
      const newSessionId = assertDistinctSessionHasMarker(h.home, h.sessionId, "PING_TRANSITION_SLOW30", "/new (30s hold)");
      const newLog = readFileSync(join(sessionDir(h.home, newSessionId), "log.jsonl"), "utf8");
      expect(newLog).not.toContain(TRANSITION_SLOW_MARKER);
      expect(newLog).not.toContain("INTERNAL_HANDOFF_4e12");
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: typing message + Enter during /new sends to new chat, not old", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const cmdOffset = h.pty.output().length;
      h.pty.write("/new\rPING_TRANSITION_AFTER_NEW\r");
      expect(await waitForPredicate(() => h.pty.plain(cmdOffset).includes("Run /help for commands"), TRANSITION_POST_SAVE_TIMEOUT_MS, 5), `/new did not settle; ${compactionDiag(h, cmdOffset)}`).toBe(true);
      expect(await waitForPredicate(() => h.pty.plain(cmdOffset).includes("PONG_TRANSITION_AFTER_NEW"), 10_000, 10), `follow-up prompt was lost after /new; ${compactionDiag(h, cmdOffset)}`).toBe(true);
      const pingReq = h.gateway.requests.findLast((r) => r.body.includes("PING_TRANSITION_AFTER_NEW"));
      expect(pingReq).toBeDefined();
      expect(pingReq!.body).not.toContain("INTERNAL_HANDOFF_4e12");
      expect(pingReq!.body).not.toContain(TRANSITION_SEED_HEAD);
      assertDistinctSessionHasMarker(h.home, h.sessionId, "PING_TRANSITION_AFTER_NEW", "/new+prompt");
      expect(await waitForPredicate(() => h.originalCheckpoints() === 1, TRANSITION_POST_SAVE_TIMEOUT_MS, 5)).toBe(true);
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: Esc while /new waits on compaction follow-up stays responsive", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const cmdOffset = h.pty.output().length;
      h.pty.write("/new\r");
      const accepted = await waitForPredicate(
        () => h.summary2.isCancelled() || h.pty.plain(cmdOffset).length > 0,
        TRANSITION_RESPONSE_TIMEOUT_MS,
        1,
      );
      expect(accepted, `/new before Esc not accepted within ${TRANSITION_RESPONSE_TIMEOUT_MS}ms; ${compactionDiag(h, cmdOffset)}`).toBe(true);

      const escOff = h.pty.output().length;
      const escStart = performance.now();
      h.pty.write("\x1b");
      await waitForPredicate(
        () => /esc again|esc esc|Session change cancelled/i.test(h.pty.plain(escOff)) ||
          (h.pty.plain(escOff).includes("Run /help for commands") && performance.now() - escStart >= 45) ||
          !h.isAlive(),
        TRANSITION_RESPONSE_TIMEOUT_MS,
        1,
      );
      if (/esc again|esc esc/i.test(h.pty.plain(escOff))) {
        h.pty.write("\x1b");
      }

      await verifyComposerEchoes(h, "ALIVE_PROBE_ESC", "Esc during /new");
      if (!h.summary2.isCancelled()) {
        h.summary2.release(HANDOFF);
      }
      await h.quitCleanly();
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: double Ctrl+C while /new waits on compaction follow-up exits cleanly", async () => {
    const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
    try {
      await startHeldCompaction(h);
      const cmdOffset = h.pty.output().length;
      h.pty.write("/new\r");
      const accepted = await waitForPredicate(
        () => h.summary2.isCancelled() || h.pty.plain(cmdOffset).length > 0,
        TRANSITION_RESPONSE_TIMEOUT_MS,
        1,
      );
      expect(accepted, `/new before Ctrl+C not accepted within ${TRANSITION_RESPONSE_TIMEOUT_MS}ms; ${compactionDiag(h, cmdOffset)}`).toBe(true);

      const ccOff = h.pty.output().length;
      h.pty.write("\x03");
      await waitForPredicate(
        () => !h.isAlive() || /press ctrl\+c|What can fx do/i.test(h.pty.plain(ccOff)),
        TRANSITION_RESPONSE_TIMEOUT_MS,
        1,
      );
      if (h.isAlive() && /What can fx do/i.test(h.pty.plain(ccOff)) && !/press ctrl\+c/i.test(h.pty.plain(ccOff))) {
        h.pty.write("\x03");
        await waitForPredicate(
          () => !h.isAlive() || /press ctrl\+c/i.test(h.pty.plain(ccOff)),
          TRANSITION_RESPONSE_TIMEOUT_MS,
          1,
        );
      }
      if (h.isAlive()) {
        h.pty.write("\x03");
      }
      const exited = await waitForPredicate(() => !h.isAlive(), TRANSITION_CTRLC_EXIT_TIMEOUT_MS, 5);
      expect(
        exited,
        `double Ctrl+C during /new did not exit within ${TRANSITION_CTRLC_EXIT_TIMEOUT_MS}ms; ${compactionDiag(h, ccOff)}`,
      ).toBe(true);
      expect(h.proc.exitCode).toBe(0);
      expect(h.pty.plain()).not.toMatch(/panic:|Segmentation fault/);
      expect(existsSync(crashReportPath(h.home))).toBe(false);
    } finally {
      await h.cleanup();
    }
  }, TRANSITION_TEST_TIMEOUT_MS);
});

function createTransitionTerminal(initialCols: number, initialRows: number) {
  const decoder = new TextDecoder();
  let cols = initialCols;
  let rows = initialRows;
  let output = "";
  let scanned = 0;
  let row = 1;
  let col = 1;
  let closed = false;

  const terminal = new Bun.Terminal({
    cols,
    rows,
    data(_term, chunk) {
      output += typeof chunk === "string" ? chunk : decoder.decode(chunk, { stream: true });
      const slice = output.slice(scanned);
      TRANSITION_PROBE_RE.lastIndex = 0;
      let lastEnd = 0;
      let match: RegExpExecArray | null;
      while ((match = TRANSITION_PROBE_RE.exec(slice)) !== null) {
        const seq = match[1]!;
        lastEnd = match.index + seq.length;
        if (seq.endsWith("G") && match[5]) {
          col = Math.max(1, Number(match[5]));
        } else if (seq.endsWith("H")) {
          row = match[6] ? Math.max(1, Number(match[6])) : 1;
          col = match[7] ? Math.max(1, Number(match[7])) : 1;
        } else if (closed) {
          continue;
        } else if (seq === "\x1b[6n") {
          terminal.write(`\x1b[${row};${col}R`);
        } else if (seq === "\x1b[?6n") {
          terminal.write(`\x1b[?${row};${col}R`);
        } else if (seq === "\x1b[c" || seq === "\x1b[0c") {
          terminal.write("\x1b[?62;22c");
        } else if (seq === "\x1b[>c" || seq === "\x1b[>0c") {
          terminal.write("\x1b[>1;10;0c");
        } else if (seq === "\x1b[>q" || seq === "\x1b[>0q") {
          terminal.write("\x1bP>|xterm(390)\x1b\\");
        } else if (seq === "\x1b[?u") {
          terminal.write("\x1b[?0u");
        } else if (seq.startsWith("\x1b[?") && seq.endsWith("$p")) {
          const mode = match[2]!;
          terminal.write(mode === "2026" || mode === "2004" || mode === "1004" ? `\x1b[?${mode};2$y` : `\x1b[?${mode};0$y`);
        } else if (seq.startsWith("\x1b[") && seq.endsWith("$p")) {
          terminal.write(`\x1b[${match[3]!};0$y`);
        } else if (seq.startsWith("\x1b]10;?")) {
          terminal.write("\x1b]10;rgb:ffff/ffff/ffff\x1b\\");
        } else if (seq.startsWith("\x1b]11;?")) {
          terminal.write("\x1b]11;rgb:0000/0000/0000\x1b\\");
        } else if (seq.startsWith("\x1b]12;?")) {
          terminal.write("\x1b]12;rgb:ffff/ffff/ffff\x1b\\");
        } else if (seq === "\x1b[16t") {
          terminal.write("\x1b[6;16;8t");
        } else if (seq === "\x1b[18t") {
          terminal.write(`\x1b[8;${rows};${cols}t`);
        }
      }
      const rem = slice.slice(lastEnd);
      const esc = rem.lastIndexOf("\x1b");
      scanned = esc !== -1 && rem.length - esc < 24 ? scanned + lastEnd + esc : output.length;
    },
  });

  let cachedPlainLen = -1;
  let cachedPlainFrom = -1;
  let cachedPlain = "";
  return {
    terminal,
    output: () => output,
    plain: (from = 0) => {
      if (output.length !== cachedPlainLen || from !== cachedPlainFrom) {
        cachedPlain = stripTransitionAnsi(output.slice(from));
        cachedPlainLen = output.length;
        cachedPlainFrom = from;
      }
      return cachedPlain;
    },
    write: (text: string) => terminal.write(text),
    resize: (newCols: number, newRows: number, pid?: number) => {
      cols = newCols;
      rows = newRows;
      terminal.resize(newCols, newRows);
      if (pid !== undefined) {
        // Bun.Terminal does not make the slave the controlling terminal, so deliver SIGWINCH directly.
        try { process.kill(pid, "SIGWINCH"); } catch {}
      }
    },
    close: () => {
      if (closed) return;
      closed = true;
      try { terminal.close(); } catch {}
    },
  };
}

type UndrainedPromptKind = "none" | "shell" | "ask_user_question" | "route_recovery";
type UndrainedTransitionCmd = "/new" | "/clear" | "/reset" | "/fork" | "/resume";

function promptTriggerPersisted(logPath: string, kind: UndrainedPromptKind): boolean {
  if (!existsSync(logPath)) return false;
  const raw = readFileSync(logPath, "utf8");
  if (kind === "shell") return raw.includes("\"shell_1\"");
  if (kind === "ask_user_question") return raw.includes("\"ask_1\"");
  if (kind === "route_recovery") return raw.includes("\"model_recovery\"") && raw.includes("\"need_user\"");
  return true;
}

async function runUndrainedPromptTransition(
  kind: UndrainedPromptKind,
  cmd: UndrainedTransitionCmd,
  opts: { expectRefusal?: string | RegExp } = {},
) {
  const root = createIsolatedTestHome();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const forbiddenFile = join(workspace, "must-not-run");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });

  const held = createHeldSseStream();
  held.sendRaw(sseData({ type: "text-delta", id: "stream_1", delta: "STREAM_WORKING " }));
  let resolveRoute: ((res: Response) => void) | null = null;
  let routeRequestArrived = false;
  let turnRequests = 0;
  const gateway = startDynamicFakeGateway((raw) => {
    const pingMatch = /PING_PTY_[A-Z0-9_]+/.exec(raw);
    if (pingMatch) {
      return fakeGatewayFinalText(pingMatch[0].replace("PING_", "PONG_"));
    }
    turnRequests += 1;
    if (turnRequests === 1) {
      if (kind === "route_recovery") {
        routeRequestArrived = true;
        return new Promise<Response>((resolve) => { resolveRoute = resolve; });
      }
      return held.response;
    }
    return fakeGatewayFinalText("PTY_FOLLOWUP_OK");
  }, {
    models: [
      { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
      { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
    ],
  });

  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    TERM: "xterm-256color",
    TMPDIR: root,
    ...transitionLoopbackEnv(home, gateway, FAKE_GATEWAY_MODEL),
  };

  const pty = createTransitionTerminal(120, 36);
  let proc: ReturnType<typeof bunSpawnFx> | null = null;
  let cleaned = false;
  const cleanup = async () => {
    if (cleaned) return;
    cleaned = true;
    pendingTransitionCleanups.delete(cleanup);
    held.close();
    if (resolveRoute) {
      const done = resolveRoute;
      resolveRoute = null;
      done(new Response("cancelled", { status: 503 }));
    }
    if (proc && proc.exitCode === null) {
      try { process.kill(proc.pid, "SIGKILL"); } catch {}
      await proc.exited;
    }
    pty.close();
    gateway.stop();
    cleanupIsolatedTestHome(root);
  };
  pendingTransitionCleanups.add(cleanup);

  try {
    // Launch through the allowlisted bunSpawnFx door with a direct Bun.Terminal
    // PTY (note: Bun attaches stderr to the PTY when terminal is provided).
    proc = bunSpawnFx(["--ask"], { cwd: workspace, env, terminal: pty.terminal });
    const isAlive = () => proc !== null && proc.exitCode === null;
    expect(await waitForPredicate(() => pty.plain().includes("Run /help") || !isAlive(), 10_000, 10)).toBe(true);
    pty.write("READY_HANDSHAKE");
    expect(await waitForPredicate(() => pty.plain().includes("READY_HANDSHAKE") || !isAlive(), 5_000, 10)).toBe(true);
    pty.write("\x15start the turn\r");
    if (kind === "route_recovery") {
      // Wait for the post-send token-counter row (↑) so the turn-start frame is
      // settled before the handshake and burst.
      expect(await waitForPredicate(() => routeRequestArrived && pty.plain().includes("↑"), 10_000, 1)).toBe(true);
    } else {
      expect(await waitForPredicate(() => pty.plain().includes("STREAM_WORKING") || !isAlive(), 10_000, 10)).toBe(true);
    }

    const idsBefore = savedSessionIds(home);
    expect(idsBefore.length).toBe(1);
    const origSessionId = idsBefore[0]!;
    const logPath = join(sessionDir(home, origSessionId), "log.jsonl");

    // Confirm the UI completed its active-turn frame and is parked on input
    // before launching the burst (cleared with Ctrl+U prior to the command).
    const beforeHandshake = pty.output().length;
    pty.write("z");
    expect(await waitForPredicate(() => pty.plain(beforeHandshake).includes("z") || !isAlive(), 5_000, 1)).toBe(true);

    // Begin an input burst so the UI pass stays busy reading keys while the
    // worker persists and enqueues the prompt trigger; only send the transition
    // command after confirming persistence and that the prompt is still undrained.
    const burstOffset = pty.output().length;
    pty.write("a".repeat(TRANSITION_INPUT_BURST_LEN));
    if (kind === "shell") {
      held.sendRaw(
        sseData({
          type: "tool-call",
          toolCallId: "shell_1",
          toolName: "shell",
          input: { action: "run", command: `touch ${shellQuote(forbiddenFile)}` },
        }) +
        sseData({
          type: "finish",
          finishReason: { unified: "tool-calls", raw: "tool-calls" },
          usage: { inputTokens: { total: 20 }, outputTokens: { total: 20 } },
        }) +
        "data: [DONE]\n\n",
      );
      held.close();
    } else if (kind === "ask_user_question") {
      held.sendRaw(
        sseData({
          type: "tool-call",
          toolCallId: "ask_1",
          toolName: "ask_user_question",
          input: { questions: [{ question: "Pick one", options: [{ label: "Alpha" }, { label: "Beta" }] }] },
        }) +
        sseData({
          type: "finish",
          finishReason: { unified: "tool-calls", raw: "tool-calls" },
          usage: { inputTokens: { total: 20 }, outputTokens: { total: 20 } },
        }) +
        "data: [DONE]\n\n",
      );
      held.close();
    } else if (kind === "route_recovery") {
      const done = resolveRoute!;
      resolveRoute = null;
      done(new Response(
        JSON.stringify({ error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } }),
        { status: 403, headers: { "content-type": "application/json" } },
      ));
    } else {
      held.sendRaw(
        sseData({ type: "text-delta", id: "stream_1", delta: "PLAIN_DONE" }) +
        sseData({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 20 }, outputTokens: { total: 10 } },
        }) +
        "data: [DONE]\n\n",
      );
      held.close();
    }

    const persisted = await waitForPredicate(() => promptTriggerPersisted(logPath, kind), 2_000, 0);
    expect(persisted, `kind=${kind} cmd=${cmd}: prompt trigger was not persisted to ${logPath} before sending transition`).toBe(true);
    const alreadyVisible = kind !== "none" && TRANSITION_PROMPT_VISIBLE_RE.test(pty.plain(burstOffset));
    expect(alreadyVisible, `kind=${kind} cmd=${cmd}: prompt rendered before transition command (not undrained)`).toBe(false);

    const afterCmdOffset = pty.output().length;
    const cmdStart = Date.now();
    pty.write(`\x15${cmd}\r`);

    if (opts.expectRefusal) {
      const refused = await waitForPredicate(
        () => typeof opts.expectRefusal === "string" ? pty.plain(afterCmdOffset).includes(opts.expectRefusal) : opts.expectRefusal!.test(pty.plain(afterCmdOffset)),
        TRANSITION_PTY_RESET_TIMEOUT_MS,
        10,
      );
      expect(
        refused,
        `kind=${kind} cmd=${cmd}: expected refusal ${JSON.stringify(opts.expectRefusal)}; tail=${JSON.stringify(pty.plain(afterCmdOffset).slice(-200))}`,
      ).toBe(true);
      expect(existsSync(forbiddenFile)).toBe(false);
      // Cancel the pending permission/turn with Ctrl+C, confirm idle, then quit cleanly.
      const beforeCancel = pty.output().length;
      pty.write("\x03");
      const cancelled = await waitForPredicate(
        () => /PTY_FOLLOWUP_OK|What can fx do differently\?|press ctrl\+c/i.test(pty.plain(beforeCancel)) || proc!.exitCode !== null,
        TRANSITION_QUIT_TIMEOUT_MS,
        10,
      );
      expect(cancelled, `kind=${kind} cmd=${cmd}: Ctrl+C did not interrupt pending prompt; tail=${JSON.stringify(pty.plain(beforeCancel).slice(-200))}`).toBe(true);
      if (proc.exitCode === null) {
        if (/press ctrl\+c/i.test(pty.plain(beforeCancel))) {
          pty.write("\x03");
        } else {
          pty.write("\x15/quit\r");
        }
        expect(await waitForPredicate(() => proc!.exitCode !== null, TRANSITION_QUIT_TIMEOUT_MS, 10)).toBe(true);
      }
      expect(proc.exitCode).toBe(0);
      expect(existsSync(forbiddenFile)).toBe(false);
      expect(existsSync(crashReportPath(home))).toBe(false);
      return;
    }

    if (kind !== "none") {
      const responded = await waitForPredicate(
        () => pty.plain(afterCmdOffset).length > 0,
        TRANSITION_PTY_RESPONSE_TIMEOUT_MS,
        1,
      );
      expect(
        responded,
        `kind=${kind} cmd=${cmd}: UI froze (no output within ${TRANSITION_PTY_RESPONSE_TIMEOUT_MS}ms, elapsed=${Date.now() - cmdStart}ms); exitCode=${proc.exitCode} persisted=${persisted} alreadyVisible=${alreadyVisible} executed=${existsSync(forbiddenFile)} tail=""`,
      ).toBe(true);
    }

    const resetVisible = await waitForPredicate(
      () => pty.plain(afterCmdOffset).includes("Run /help for commands"),
      TRANSITION_PTY_RESET_TIMEOUT_MS,
      5,
    );
    const elapsedMs = Date.now() - cmdStart;
    const tail = pty.plain(afterCmdOffset).slice(-300);
    expect(
      resetVisible,
      `kind=${kind} cmd=${cmd}: did not reset within ${TRANSITION_PTY_RESET_TIMEOUT_MS}ms (elapsed=${elapsedMs}ms); exitCode=${proc.exitCode} persisted=${persisted} alreadyVisible=${alreadyVisible} executed=${existsSync(forbiddenFile)} tail=${JSON.stringify(tail)}`,
    ).toBe(true);

    const beforeProbe = pty.output().length;
    const probeStart = performance.now();
    pty.write("ALIVE_PTY_PROBE");
    const echoed = await waitForPredicate(
      () => pty.plain(beforeProbe).includes("ALIVE_PTY_PROBE"),
      TRANSITION_PTY_RESPONSE_TIMEOUT_MS,
      1,
    );
    expect(echoed, `kind=${kind} cmd=${cmd}: composer unresponsive after reset (elapsed=${Math.round(performance.now() - probeStart)}ms)`).toBe(true);
    pty.write("\x15");

    const pingToken = `PING_PTY_${kind.toUpperCase()}_${cmd.slice(1).toUpperCase()}`;
    const pongToken = pingToken.replace("PING_", "PONG_");
    const beforePing = pty.output().length;
    pty.write(`${pingToken}\r`);
    const gotPong = await waitForPredicate(() => pty.plain(beforePing).includes(pongToken), 10_000, 10);
    expect(gotPong, `kind=${kind} cmd=${cmd}: missing ${pongToken} after transition`).toBe(true);
    const pingReq = gateway.requests.findLast((r) => r.body.includes(pingToken));
    expect(pingReq).toBeDefined();
    expect(pingReq!.body).not.toContain("STREAM_WORKING");
    expect(turnRequests, `kind=${kind} cmd=${cmd}: pending prompt triggered an unexpected retry/tool request`).toBe(1);
    expect(existsSync(forbiddenFile)).toBe(false);
    assertDistinctSessionHasMarker(home, origSessionId, pingToken, `${kind} ${cmd}`);

    pty.write("/quit\r");
    expect(await waitForPredicate(() => proc!.exitCode !== null, TRANSITION_QUIT_TIMEOUT_MS, 10)).toBe(true);
    expect(proc.exitCode).toBe(0);
    expect(pty.plain()).not.toMatch(/panic:|Segmentation fault/);
    expect(existsSync(crashReportPath(home))).toBe(false);
  } finally {
    await cleanup();
  }
}

async function runSubagentPermissionTransition(mode: "unescalated" | "escalated_undrained") {
  const root = createIsolatedTestHome();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const forbiddenFile = join(workspace, "subagent-must-not-run");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });

  let childRequests = 0;
  let parentSawApprovalNote = false;
  let resolveApprove: ((res: Response) => void) | null = null;
  const gateway = startDynamicFakeGateway((body) => {
    const pingMatch = /PING_PTY_SUB_[A-Z0-9_]+/.exec(body);
    if (pingMatch) {
      return fakeGatewayFinalText(pingMatch[0].replace("PING_", "PONG_"));
    }
    if (body.includes("You are the subagent")) {
      childRequests += 1;
      if (childRequests === 1) {
        return fakeGatewayToolCall("child_shell_1", "shell", {
          action: "run",
          command: `touch ${shellQuote(forbiddenFile)}`,
        });
      }
      return fakeGatewayFinalText("CHILD_DONE");
    }
    if (body.includes("I wait for your approval") && !body.includes("app_helper")) {
      parentSawApprovalNote = true;
      return new Promise<Response>((resolve) => { resolveApprove = resolve; });
    }
    if (body.includes("app_helper")) return fakeGatewayFinalText("PARENT_AFTER_APPROVE");
    if (body.includes("spawn_helper")) return fakeGatewayFinalText("PARENT_DISPATCHED");
    return fakeGatewayToolCall("spawn_helper", "subagent", {
      request: { action: "message", agent: "helper", message: "HELPER_TASK run canary" },
    });
  }, {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }],
  });

  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    TERM: "xterm-256color",
    TMPDIR: root,
    ...transitionLoopbackEnv(home, gateway, FAKE_GATEWAY_MODEL),
  };

  const pty = createTransitionTerminal(120, 36);
  let proc: ReturnType<typeof bunSpawnFx> | null = null;
  let cleaned = false;
  const cleanup = async () => {
    if (cleaned) return;
    cleaned = true;
    pendingTransitionCleanups.delete(cleanup);
    if (resolveApprove) {
      const done = resolveApprove;
      resolveApprove = null;
      done(new Response("cancelled", { status: 503 }));
    }
    if (proc && proc.exitCode === null) {
      try { process.kill(proc.pid, "SIGKILL"); } catch {}
      await proc.exited;
    }
    pty.close();
    gateway.stop();
    cleanupIsolatedTestHome(root);
  };
  pendingTransitionCleanups.add(cleanup);

  try {
    proc = bunSpawnFx(["--ask"], { cwd: workspace, env, terminal: pty.terminal });
    const isAlive = () => proc !== null && proc.exitCode === null;
    expect(await waitForPredicate(() => pty.plain().includes("Run /help") || !isAlive(), 10_000, 10)).toBe(true);
    pty.write("READY_SUB");
    expect(await waitForPredicate(() => pty.plain().includes("READY_SUB") || !isAlive(), 5_000, 1)).toBe(true);
    pty.write("\x15start helper\r");

    expect(await waitForPredicate(() => parentSawApprovalNote && anySessionLogContains(home, "\"child_shell_1\""), 10_000, 5)).toBe(true);
    expect(existsSync(forbiddenFile)).toBe(false);
    const idsBefore = new Set(savedSessionIds(home));
    expect(idsBefore.size).toBeGreaterThanOrEqual(2);

    expect(await waitForPredicate(() => resolveApprove !== null, 5_000, 5)).toBe(true);
    let appPersisted = false;
    let alreadyVisible = false;
    if (mode === "escalated_undrained") {
      const h0 = pty.output().length;
      pty.write("z");
      expect(await waitForPredicate(() => pty.plain(h0).includes("z") || !isAlive(), 5_000, 1)).toBe(true);
      const burstOffset = pty.output().length;
      pty.write("a".repeat(TRANSITION_INPUT_BURST_LEN));
      const done = resolveApprove!;
      resolveApprove = null;
      done(fakeGatewayToolCall("app_helper", "subagent", { request: { action: "approve", agent: "helper" } }));
      appPersisted = await waitForPredicate(() => anySessionLogContains(home, "\"app_helper\""), 3_000, 0);
      expect(appPersisted, "subagent escalate call app_helper was not persisted before /new").toBe(true);
      alreadyVisible = TRANSITION_PROMPT_VISIBLE_RE.test(pty.plain(burstOffset));
      expect(alreadyVisible, "escalated subagent approval card rendered before /new (not undrained)").toBe(false);
    } else {
      // Keep the composer non-empty while the parent finishes without answering
      // so the typing gate holds the unanswered approval off-screen instead of
      // opening a lent approval card whose Enter would approve the command.
      const draftOff = pty.output().length;
      pty.write("/new");
      expect(await waitForPredicate(() => pty.plain(draftOff).includes("/new") || !isAlive(), 5_000, 1)).toBe(true);
      const done = resolveApprove!;
      resolveApprove = null;
      done(fakeGatewayFinalText("PARENT_NOTED_APPROVAL"));
      expect(await waitForPredicate(() => pty.plain().includes("PARENT_NOTED_APPROVAL"), 5_000, 5)).toBe(true);
    }

    const afterCmdOffset = pty.output().length;
    const cmdStart = performance.now();
    pty.write(mode === "escalated_undrained" ? "\x15/new\r" : "\r");

    const responded = await waitForPredicate(
      () => pty.plain(afterCmdOffset).length > 0,
      TRANSITION_PTY_RESPONSE_TIMEOUT_MS,
      1,
    );
    expect(
      responded,
      `subagent(${mode}): UI froze (no output within ${TRANSITION_PTY_RESPONSE_TIMEOUT_MS}ms, elapsed=${Math.round(performance.now() - cmdStart)}ms); exitCode=${proc.exitCode} childPersisted=true appPersisted=${appPersisted} alreadyVisible=${alreadyVisible} executed=${existsSync(forbiddenFile)} tail=""`,
    ).toBe(true);

    const resetVisible = await waitForPredicate(
      () => pty.plain(afterCmdOffset).includes("Run /help for commands"),
      TRANSITION_PTY_RESET_TIMEOUT_MS,
      5,
    );
    expect(
      resetVisible,
      `subagent(${mode}): /new did not reset within ${TRANSITION_PTY_RESET_TIMEOUT_MS}ms; tail=${JSON.stringify(pty.plain(afterCmdOffset).slice(-240))}`,
    ).toBe(true);
    expect(existsSync(forbiddenFile)).toBe(false);

    const probeOff = pty.output().length;
    const probeStart = performance.now();
    pty.write("ALIVE_SUB_PROBE");
    expect(
      await waitForPredicate(() => pty.plain(probeOff).includes("ALIVE_SUB_PROBE"), TRANSITION_PTY_RESPONSE_TIMEOUT_MS, 1),
      `subagent(${mode}): composer unresponsive after reset (elapsed=${Math.round(performance.now() - probeStart)}ms)`,
    ).toBe(true);
    pty.write("\x15");

    const pingToken = `PING_PTY_SUB_${mode.toUpperCase()}`;
    const pongToken = pingToken.replace("PING_", "PONG_");
    const pingOff = pty.output().length;
    pty.write(`${pingToken}\r`);
    expect(await waitForPredicate(() => pty.plain(pingOff).includes(pongToken), 10_000, 10)).toBe(true);
    expect(existsSync(forbiddenFile)).toBe(false);
    const idsAfter = savedSessionIds(home);
    const created = idsAfter.filter((id) => !idsBefore.has(id));
    expect(created.length, `subagent ${mode}: expected a brand-new session after /new`).toBeGreaterThanOrEqual(1);
    for (const oldId of idsBefore) {
      expect(readFileSync(join(sessionDir(home, oldId), "log.jsonl"), "utf8")).not.toContain(pingToken);
    }
    expect(created.some((id) => readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8").includes(pingToken))).toBe(true);

    pty.write("/quit\r");
    expect(await waitForPredicate(() => proc!.exitCode !== null, TRANSITION_QUIT_TIMEOUT_MS, 10)).toBe(true);
    expect(proc.exitCode).toBe(0);
    expect(existsSync(forbiddenFile)).toBe(false);
    expect(pty.plain()).not.toMatch(/panic:|Segmentation fault/);
    expect(existsSync(crashReportPath(home))).toBe(false);
  } finally {
    await cleanup();
  }
}

const TRANSITION_WAIT_NOTICE_TEXT = "Stopping current turn";
const TRANSITION_WAIT_HOLD_PY = [
  "import os, signal, sys",
  "signal.signal(signal.SIGINT, signal.SIG_IGN)",
  "signal.signal(signal.SIGTERM, signal.SIG_IGN)",
  "open(sys.argv[1], 'w').close()",
  "fd = os.open(sys.argv[2], os.O_RDONLY)",
  "os.read(fd, 1)",
  "os.close(fd)",
].join("; ");

async function runSlowOrFastWaitNotice(mode: "slow_settle" | "slow_esc" | "fast_settle") {
  const root = createIsolatedTestHome();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const ready = join(root, "ready");
  const fifo = join(root, "gate.fifo");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  execFileSync("mkfifo", [fifo]);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false }));

  const held = createHeldSseStream();
  held.sendRaw(sseData({ type: "text-delta", id: "fast_1", delta: "STREAM_FAST_START " }));
  let reqs = 0;
  const gateway = startDynamicFakeGateway((raw) => {
    const ping = /PING_WN_[A-Z0-9_]+/.exec(raw);
    if (ping) return fakeGatewayFinalText(ping[0].replace("PING_", "PONG_"));
    reqs += 1;
    if (reqs === 1 && mode !== "fast_settle") {
      return fakeGatewayToolCall("hold_1", "shell", {
        action: "run",
        command: `python3 -c ${shellQuote(TRANSITION_WAIT_HOLD_PY)} ${shellQuote(ready)} ${shellQuote(fifo)}`,
      });
    }
    if (reqs === 1) return held.response;
    return fakeGatewayFinalText("WN_OK");
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });

  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    TERM: "xterm-256color",
    TMPDIR: root,
    ...transitionLoopbackEnv(home, gateway, FAKE_GATEWAY_MODEL),
  };
  const pty = createTransitionTerminal(110, 24);
  let proc: ReturnType<typeof bunSpawnFx> | null = null;
  let cleaned = false;
  const releaseFifo = () => {
    try {
      const fd = openSync(fifo, fsConstants.O_WRONLY | fsConstants.O_NONBLOCK);
      try { writeSync(fd, "x"); } finally { closeSync(fd); }
    } catch {}
  };
  const cleanup = async () => {
    if (cleaned) return;
    cleaned = true;
    pendingTransitionCleanups.delete(cleanup);
    held.close();
    releaseFifo();
    if (proc && proc.exitCode === null) {
      try { process.kill(proc.pid, "SIGKILL"); } catch {}
      await proc.exited;
    }
    pty.close();
    gateway.stop();
    cleanupIsolatedTestHome(root);
  };
  pendingTransitionCleanups.add(cleanup);
  try {
    proc = bunSpawnFx(["--auto"], { cwd: workspace, env, terminal: pty.terminal });
    const isAlive = () => proc !== null && proc.exitCode === null;
    expect(await waitForPredicate(() => pty.plain().includes("Run /help") || !isAlive(), 10_000, 5)).toBe(true);
    pty.write("READY_WN");
    expect(await waitForPredicate(() => pty.plain().includes("READY_WN") || !isAlive(), 5_000, 1)).toBe(true);
    pty.write("\x15run notice test\r");
    if (mode === "fast_settle") {
      expect(await waitForPredicate(() => pty.plain().includes("STREAM_FAST_START") || !isAlive(), 10_000, 2)).toBe(true);
    } else {
      expect(await waitForPredicate(() => existsSync(ready) || !isAlive(), 10_000, 5)).toBe(true);
    }
    const origIds = savedSessionIds(home);
    expect(origIds.length).toBe(1);
    const origId = origIds[0]!;

    const cmdOff = pty.output().length;
    const cmdStart = performance.now();
    pty.write("\x15/new\r");
    if (mode === "fast_settle") {
      expect(await waitForPredicate(() => pty.plain(cmdOff).includes("Run /help for commands"), 2_000, 1)).toBe(true);
      const elapsed = performance.now() - cmdStart;
      expect(elapsed, `fast /new took ${elapsed}ms`).toBeLessThan(200);
      expect(pty.plain(cmdOff), "fast /new flashed wait notice").not.toContain(TRANSITION_WAIT_NOTICE_TEXT);
      expect(anySessionLogContains(home, TRANSITION_WAIT_NOTICE_TEXT)).toBe(false);
    } else {
      const saw = await waitForPredicate(() => pty.plain(cmdOff).includes(TRANSITION_WAIT_NOTICE_TEXT), 600, 5);
      const seenAt = performance.now() - cmdStart;
      expect(saw, `${mode}: wait notice did not appear within 600ms; tail=${JSON.stringify(pty.plain(cmdOff).slice(-250))}`).toBe(true);
      expect(seenAt, `${mode}: wait notice flashed too early at ${seenAt}ms`).toBeGreaterThanOrEqual(150);
      expect(pty.plain(cmdOff)).toContain("Stopping current turn · esc to cancel");
      if (mode === "slow_esc") {
        const escOff = pty.output().length;
        pty.write("\x1b");
        expect(await waitForPredicate(() => pty.plain(escOff).includes("Session change cancelled"), 2_000, 5)).toBe(true);
        const afterOff = pty.output().length;
        releaseFifo();
        pty.write("AFTER_ESC_PROBE");
        expect(await waitForPredicate(() => pty.plain(afterOff).includes("AFTER_ESC_PROBE"), 1_000, 2)).toBe(true);
        expect(pty.plain(afterOff), "wait notice leaked into output after Esc").not.toContain(TRANSITION_WAIT_NOTICE_TEXT);
        expect(savedSessionIds(home)).toEqual([origId]);
      } else {
        releaseFifo();
        expect(await waitForPredicate(() => pty.plain(cmdOff).includes("Run /help for commands"), 3_000, 5)).toBe(true);
        const afterOff = pty.output().length;
        const tok = "PING_WN_SLOW_SETTLE";
        pty.write(`${tok}\r`);
        expect(await waitForPredicate(() => pty.plain(afterOff).includes("PONG_WN_SLOW_SETTLE"), 10_000, 5)).toBe(true);
        expect(pty.plain(afterOff), "wait notice leaked into output after settle").not.toContain(TRANSITION_WAIT_NOTICE_TEXT);
        assertDistinctSessionHasMarker(home, origId, tok, mode);
      }
      expect(anySessionLogContains(home, TRANSITION_WAIT_NOTICE_TEXT)).toBe(false);
    }
    expect(pty.plain()).not.toMatch(/panic:|Segmentation fault/);
    expect(existsSync(crashReportPath(home))).toBe(false);
  } finally {
    await cleanup();
  }
}

describe.skipIf(typeof Bun.Terminal !== "function")("pty: session transition stays responsive", () => {
  test("session transition stays responsive: control /new after rapid input burst without pending prompt", async () => {
    await runUndrainedPromptTransition("none", "/new");
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: control /fork and /resume reject cleanly during undrained shell prompt", async () => {
    await runUndrainedPromptTransition("shell", "/fork", {
      expectRefusal: "/fork is available once the current turn",
    });
    await runUndrainedPromptTransition("shell", "/resume", {
      expectRefusal: /resume is unavailable/i,
    });
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: control /new while subagent waits un-escalated shell permission stops cleanly", async () => {
    await runSubagentPermissionTransition("unescalated");
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: /new during undrained parent-escalated subagent shell approval cancels cleanly", async () => {
    await runSubagentPermissionTransition("escalated_undrained");
  }, TRANSITION_TEST_TIMEOUT_MS);

  for (const kind of ["shell", "ask_user_question", "route_recovery"] as const) {
    for (const cmd of ["/new", "/clear", "/reset"] as const) {
      test(`session transition stays responsive: ${cmd} during undrained ${kind} prompt cancels cleanly`, async () => {
        await runUndrainedPromptTransition(kind, cmd);
      }, TRANSITION_TEST_TIMEOUT_MS);
    }
  }

  test("session transition stays responsive: fixed-seed fuzz (seed=70092026, 22 rounds) during undrained prompts and compaction", async () => {
    let state = 70092026 >>> 0;
    const nextU32 = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const cmds = ["/new", "/clear", "/reset"] as const;
    const kinds = ["shell", "ask_user_question", "route_recovery"] as const;
    const compactionRounds = 2;
    const promptRounds = 20;

    // 1. Compaction follow-up rounds with fuzzed reset command + Esc/Ctrl+C/typing order.
    for (let compIdx = 0; compIdx < compactionRounds; compIdx += 1) {
      const h = await withCompactionTransitionHarness({ holdSecondSummary: true });
      try {
        await startHeldCompaction(h);
        const cmd = cmds[nextU32() % cmds.length]!;
        const off = h.pty.output().length;
        const sendEsc = (nextU32() % 2) === 0;
        const sendCtrlC = !sendEsc && (nextU32() % 2) === 0;
        const typeFirst = (nextU32() % 2) === 0;
        h.pty.write(`${cmd}\r`);
        if (typeFirst) h.pty.write(`KZC${compIdx}`);
        if (sendEsc) h.pty.write("\x1b");
        else if (sendCtrlC) h.pty.write("\x03");
        if (!typeFirst) h.pty.write(`KZC${compIdx}`);
        const alive = await waitForPredicate(
          () => !h.isAlive() || h.pty.plain(off).includes(`ZC${compIdx}`) || h.pty.plain(off).includes("Run /help for commands"),
          TRANSITION_RESPONSE_TIMEOUT_MS,
          1,
        );
        expect(alive, `fuzz compaction round=${compIdx} cmd=${cmd}: unresponsive > ${TRANSITION_RESPONSE_TIMEOUT_MS}ms`).toBe(true);
        expect(h.pty.plain()).not.toMatch(/panic:|Segmentation fault/);
        expect(existsSync(crashReportPath(h.home))).toBe(false);
        if (!h.summary2.isCancelled()) h.summary2.release(HANDOFF);
        await h.quitCleanly();
      } finally {
        await h.cleanup();
      }
    }

    // 2. Undrained prompt rounds with fuzzed kind, reset command, Esc, and Ctrl+C.
    const root = createIsolatedTestHome();
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const forbiddenFile = join(workspace, "fuzz-must-not-run");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });

    let roundKind: (typeof kinds)[number] = "shell";
    let held: ReturnType<typeof createHeldSseStream> | null = null;
    let resolveRoute: ((res: Response) => void) | null = null;
    let routeArrived = false;
    let roundIdx = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      if (raw.includes(`PING_FUZZ_${roundIdx}`)) return fakeGatewayFinalText(`PONG_FUZZ_${roundIdx}`);
      if (raw.includes(`FUZZ_TRIGGER_${roundIdx}`)) {
        if (roundKind === "route_recovery") {
          routeArrived = true;
          return new Promise<Response>((resolve) => { resolveRoute = resolve; });
        }
        held = createHeldSseStream();
        held.sendRaw(sseData({ type: "text-delta", id: `f_${roundIdx}`, delta: `FUZZ_WORK_${roundIdx} ` }));
        return held.response;
      }
      return fakeGatewayFinalText("FUZZ_OK");
    }, {
      models: [
        { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
        { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
      ],
    });
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      TERM: "xterm-256color",
      TMPDIR: root,
      ...transitionLoopbackEnv(home, gateway, FAKE_GATEWAY_MODEL),
    };
    const pty = createTransitionTerminal(120, 36);
    let proc: ReturnType<typeof bunSpawnFx> | null = null;
    let cleaned = false;
    const cleanup = async () => {
      if (cleaned) return;
      cleaned = true;
      pendingTransitionCleanups.delete(cleanup);
      held?.close();
      if (resolveRoute) { resolveRoute(new Response("cancelled", { status: 503 })); resolveRoute = null; }
      if (proc && proc.exitCode === null) {
        try { process.kill(proc.pid, "SIGKILL"); } catch {}
        await proc.exited;
      }
      pty.close();
      gateway.stop();
      cleanupIsolatedTestHome(root);
    };
    pendingTransitionCleanups.add(cleanup);
    try {
      proc = bunSpawnFx(["--ask"], { cwd: workspace, env, terminal: pty.terminal });
      const isAlive = () => proc !== null && proc.exitCode === null;
      expect(await waitForPredicate(() => pty.plain().includes("Run /help") || !isAlive(), 10_000, 5)).toBe(true);
      pty.write("READY_FUZZ");
      expect(await waitForPredicate(() => pty.plain().includes("READY_FUZZ") || !isAlive(), 5_000, 2)).toBe(true);

      let completedRounds = 0;
      for (roundIdx = 0; roundIdx < promptRounds; roundIdx += 1) {
        roundKind = kinds[nextU32() % kinds.length]!;
        const cmd = cmds[nextU32() % cmds.length]!;
        const sendEsc = (nextU32() % 2) === 0;
        const sendCtrlC = !sendEsc && (nextU32() % 3) === 0;
        const cmdFirst = (nextU32() % 3) === 0;
        const typeBeforeCtrl = (nextU32() % 2) === 0;
        const secondCmd = (nextU32() % 4) === 0 ? cmds[nextU32() % cmds.length]! : null;
        held = null;
        resolveRoute = null;
        routeArrived = false;

        const trigOff = pty.output().length;
        pty.write(`\x15FUZZ_TRIGGER_${roundIdx}\r`);
        if (roundKind === "route_recovery") {
          expect(await waitForPredicate(() => routeArrived && pty.plain(trigOff).includes("↑"), 10_000, 1)).toBe(true);
        } else {
          expect(await waitForPredicate(() => pty.plain(trigOff).includes(`FUZZ_WORK_${roundIdx}`), 3_000, 2), `fuzz round=${roundIdx} kind=${roundKind} reqs=${gateway.requests.length} tail=${JSON.stringify(pty.plain(trigOff).slice(-200))}`).toBe(true);
        }

        const cmdOff = pty.output().length;
        const callId = `fz_${roundIdx}`;
        const triggerPrompt = () => {
          if (roundKind === "shell" && held) {
            held.sendRaw(
              sseData({ type: "tool-call", toolCallId: callId, toolName: "shell", input: { action: "run", command: `touch ${shellQuote(forbiddenFile)}` } }) +
              sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 10 }, outputTokens: { total: 10 } } }) +
              "data: [DONE]\n\n",
            );
            held.close();
          } else if (roundKind === "ask_user_question" && held) {
            held.sendRaw(
              sseData({ type: "tool-call", toolCallId: callId, toolName: "ask_user_question", input: { questions: [{ question: "Pick", options: [{ label: "A" }, { label: "B" }] }] } }) +
              sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 10 }, outputTokens: { total: 10 } } }) +
              "data: [DONE]\n\n",
            );
            held.close();
          } else if (roundKind === "route_recovery" && resolveRoute) {
            const done = resolveRoute;
            resolveRoute = null;
            done(new Response(JSON.stringify({ error: { code: "credit_card_required", message: "Buy credits." } }), { status: 403, headers: { "content-type": "application/json" } }));
          }
        };
        const probe = `KZ${roundIdx}`;
        if (!cmdFirst) triggerPrompt();
        pty.write(`\x15${cmd}\r`);
        if (cmdFirst) triggerPrompt();
        if (secondCmd) pty.write(`${secondCmd}\r`);
        if (typeBeforeCtrl) pty.write(probe);
        if (sendEsc) pty.write("\x1b");
        if (sendCtrlC) pty.write("\x03");
        if (!typeBeforeCtrl) pty.write(probe);

        const alive = await waitForPredicate(
          () => !isAlive() || pty.plain(cmdOff).includes(`Z${roundIdx}`) || pty.plain(cmdOff).includes("Run /help for commands"),
          TRANSITION_RESPONSE_TIMEOUT_MS,
          1,
        );
        expect(alive, `fuzz round=${roundIdx} kind=${roundKind} cmd=${cmd} esc=${sendEsc} cc=${sendCtrlC} first=${cmdFirst}: unresponsive > ${TRANSITION_RESPONSE_TIMEOUT_MS}ms`).toBe(true);
        expect(existsSync(forbiddenFile), `fuzz round=${roundIdx}: forbidden shell executed`).toBe(false);
        expect(pty.plain()).not.toMatch(/panic:|Segmentation fault/);
        expect(existsSync(crashReportPath(home))).toBe(false);
        completedRounds += 1;

        if (!isAlive()) break;
        const resetOff = pty.output().length;
        pty.write("\x15/new\r");
        expect(await waitForPredicate(() => !isAlive() || pty.plain(resetOff).includes("Run /help for commands"), TRANSITION_PTY_RESET_TIMEOUT_MS, 5)).toBe(true);
        if (!isAlive()) break;
        const pingOff = pty.output().length;
        pty.write(`\x15PING_FUZZ_${roundIdx}\r`);
        expect(await waitForPredicate(() => !isAlive() || pty.plain(pingOff).includes(`PONG_FUZZ_${roundIdx}`), 10_000, 5), `fuzz round=${roundIdx}: missing PONG`).toBe(true);
      }
      expect(completedRounds, `expected all ${promptRounds} fuzz prompt rounds to execute`).toBe(promptRounds);

      if (isAlive()) {
        pty.write("\x15/quit\r");
        expect(await waitForPredicate(() => !isAlive(), TRANSITION_QUIT_TIMEOUT_MS, 5)).toBe(true);
      }
      expect(proc.exitCode).toBe(0);
      expect(existsSync(forbiddenFile)).toBe(false);
      expect(pty.plain()).not.toMatch(/panic:|Segmentation fault/);
      expect(existsSync(crashReportPath(home))).toBe(false);
    } finally {
      await cleanup();
    }
  }, 60_000);

  test("session transition stays responsive: slow /new wait shows debounced wait notice and clears on settle", async () => {
    await runSlowOrFastWaitNotice("slow_settle");
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: slow /new wait shows debounced wait notice and clears on Esc", async () => {
    await runSlowOrFastWaitNotice("slow_esc");
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: fast /new does not flash wait notice", async () => {
    await runSlowOrFastWaitNotice("fast_settle");
  }, TRANSITION_TEST_TIMEOUT_MS);

  test("session transition stays responsive: fixed-seed fuzz (seed=70092028) fast and slow /new wait notice", async () => {
    let state = 70092028 >>> 0;
    const nextU32 = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const modes = ["fast_settle", "slow_settle", "slow_esc"] as const;
    for (let i = 0; i < 3; i += 1) {
      const m = i === 0 ? "slow_settle" : i === 1 ? "fast_settle" : modes[nextU32() % modes.length]!;
      await runSlowOrFastWaitNotice(m);
    }
  }, TRANSITION_TEST_TIMEOUT_MS);
});
