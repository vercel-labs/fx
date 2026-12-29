import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { traceReportNames, waitForNewTraceReport } from "./trace-report";
import { endedLogLines, logLines, onlySessionId, parseCompleteJsonlLines, savedSession, savedText, savedToolCallIds, sessionDir } from "./saved-sessions";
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
const { FX_BIN, HAS_API_KEY } = await import("../evals/eval-helpers");
const { bunSpawnFx } = await import("./fx-spawn");
const {
  BROKEN_SUMMARY_KINDS,
  FuzzTrace,
  TUI_FUZZ_SEEDS,
  assertWholeLog,
  buildBrokenSummaryResponse,
  formatSeed,
  isNightlyFuzz,
  mulberry32,
  pickBrokenSummaryKind,
  raceDeadline,
  shouldRunAsyncCompaction,
  startRawResetProxy,
  waitForFileMatch,
} = await import("./async-compaction-fuzz-helper");
import type { BrokenSummaryKind } from "./async-compaction-fuzz-helper";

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
  `Compaction can drop the saved thinking of ${FAKE_GATEWAY_MODEL}, so the next reply may miss some context. Press Esc to cancel.`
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
      await live.waitForPane((pane) => pane.includes(NOTICE_REJECTION) && pane.includes("press Esc"), 15_000);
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

const asyncCompactionBin = FX_BIN;
const skipAsyncCompactionTui = !tmuxAvailable() || (existsSync(asyncCompactionBin) && !shouldRunAsyncCompaction(asyncCompactionBin));

// With `context_window = 128_000` and `max_tokens = 8_192`, `usable = 119_808`
// and default `auto_compact_percent = 80` (`compact_at = 95_846`, `duePoint ≈
// 96_740`). Two seed turns of 3,400 lines place Turn 3 at ~92.5k estimated
// tokens (~77% of usable): above 72% (`86_261` usable / `87_513` duePoint /
// `92_160` window) and below 80% so foreground auto-compaction does not run.
const ASYNC_SEED_LINES = 3_400;
const ASYNC_SEED_TOOL_MARKER = "SEED_TOOL_OUTPUT_T1_9f4c";
const ASYNC_TURN3_PROMPT = "Give a short status update.";
const ASYNC_TURN3_DONE = "TURN3_OK_6a29";
const ASYNC_TURN4_PROMPT = "Follow up with one short line.";
const ASYNC_TURN4_DONE = "TURN4_OK_8b41";
const ASYNC_ALT_MODEL = "fixture/alt-model";
// Exact TUI main-screen text rendered via `activity_status.compactionFeedbackLabel`
// (`src/core/output/activity_status.zig:66`) when `compaction_activity` settles
// with `publication == .uncertain` and `app_process_runtime.zig:300` marks the
// error handled (matching `tests/e2e/sessions.test.ts:2089, 2265`).
const ASYNC_UNCERTAIN_TEXT = "Compaction could not confirm saved context. Reopen the session before retrying.";
const ASYNC_HANDOFF_LARGE = [
  HANDOFF,
  ...Array.from({ length: 120 }, (_, i) => `F${i + 2}: retained fact ${i + 2} alpha beta gamma delta epsilon zeta eta theta.`),
].join("\n");

let cachedShLimitBlock: number | undefined;
function shLimitBlock(root: string): number {
  if (cachedShLimitBlock !== undefined) return cachedShLimitBlock;
  const probe = join(root, `ulimit-probe-${process.pid}`);
  Bun.spawnSync(["/bin/sh", "-c", `trap '' XFSZ; ulimit -f 1; head -c 4096 /dev/zero > ${shellQuote(probe)}`]);
  cachedShLimitBlock = statSync(probe).size;
  rmSync(probe, { force: true });
  expect(cachedShLimitBlock).toBeGreaterThan(0);
  return cachedShLimitBlock;
}

function isCompactionSummaryRequest(raw: string): boolean {
  const request = JSON.parse(raw);
  return (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
    raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
}

function normalizePane(text: string): string {
  return text.replace(/\s+/g, " ");
}

async function waitForTurnSettled(
  terminal: InstanceType<typeof TmuxSession>,
  done: string,
  onPane?: (pane: string) => void,
  timeoutMs = 20_000,
): Promise<string> {
  return terminal.waitForPane((pane) => {
    onPane?.(pane);
    return pane.includes(done) && hasEmptyComposer(pane) && turnSettled(pane);
  }, timeoutMs);
}

async function readCtrlOBottom(
  terminal: InstanceType<typeof TmuxSession>,
  predicate: (pane: string) => boolean = () => true,
  timeoutMs = 10_000,
): Promise<string> {
  await terminal.sendKeys("C-o");
  await terminal.waitForText("esc close", 5_000);
  await terminal.sendKeys("End");
  const pane = await terminal.waitForPane(
    (text) => text.includes("esc close") && predicate(text),
    timeoutMs,
  );
  await terminal.sendKeys("C-o");
  await terminal.waitForComposer(5_000);
  return pane;
}

async function asyncCompactionFixture(options: {
  summaryMode: "hold" | "unauthorized" | "hold-large";
  holdTurn3?: boolean;
  extraModels?: Array<{ id: string; context_window: number; max_tokens: number }>;
  turn4Reply?: string;
  onSummary?: (raw: string) => Response | Promise<Response>;
  onOrdinary?: (raw: string) => Response | Promise<Response>;
}) {
  const root = mkdtempSync(join(tmpdir(), "fx-tui-bgc-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({
    model: FAKE_GATEWAY_MODEL, auto_upgrade: false,
  }));

  const seedLine = "history alpha beta gamma delta sample line\n";
  const seedReply = (turn: number) =>
    `${turn === 1 ? HEAD : `HISTORY_MIDDLE_${turn}`}\n${nonRepeatingText(seedLine.length * ASYNC_SEED_LINES, turn * 1000, seedLine)}SEED_DONE_${turn}${turn === 2 ? `\n${TAIL}` : ""}`;
  const handoff = options.summaryMode === "hold-large" ? ASYNC_HANDOFF_LARGE : HANDOFF;
  const summaryHold = heldFakeGatewayFinalText();
  const turn3Hold = heldFakeGatewayFinalText();
  let summaryHoldReleased = false;
  let turn3HoldUsed = false;
  let phase: "seed" | "live" = "seed";
  let summaries = 0;
  let ordinary = 0;
  let turn3Body = "";
  const requests: object[] = [];
  let terminal: InstanceType<typeof TmuxSession> | undefined;
  let launchIndex = 0;
  let lastTracePath = "";
  const tapes: string[] = [];
  const stderrPaths: string[] = [];

  const gateway = startDynamicFakeGateway((raw) => {
    const summary = isCompactionSummaryRequest(raw);
    requests.push({
      phase, summary, at: Date.now(), bytes: raw.length,
      head: raw.includes(HEAD), tail: raw.includes(TAIL), handoff: raw.includes("INTERNAL_HANDOFF_4e12"),
      turn3: raw.includes(ASYNC_TURN3_PROMPT), turn4: raw.includes(ASYNC_TURN4_PROMPT),
    });
    if (summary) {
      summaries++;
      if (phase === "live" && options.onSummary) return options.onSummary(raw);
      if (options.summaryMode === "unauthorized") {
        return Response.json({ error: { message: "Invalid API key" } }, { status: 401 });
      }
      if (phase === "live" && summaries === 1) return summaryHold.response;
      // Follow-up compaction notes requests need a fresh Response body.
      return fakeGatewayFinalText(handoff);
    }
    if (phase === "seed") {
      const seedRead = `seed-read-${ordinary + 1}`;
      if (!raw.includes(`"${seedRead}"`)) return fakeGatewayToolCall(seedRead, "read_file", { path: "seed-notes.txt" });
      ordinary++;
      // Omit `usage` so `fx` keeps its text estimate instead of scaling to 3 tokens.
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: seedReply(ordinary) },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    ordinary++;
    if (options.onOrdinary) return options.onOrdinary(raw);
    if (raw.includes(ASYNC_TURN4_PROMPT)) return fakeGatewayFinalText(options.turn4Reply ?? ASYNC_TURN4_DONE);
    if (turn3Body === "" && raw.includes(ASYNC_TURN3_PROMPT)) turn3Body = raw;
    if (options.holdTurn3 && !turn3HoldUsed) {
      turn3HoldUsed = true;
      return turn3Hold.response;
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: ASYNC_TURN3_DONE },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, {
    models: [
      { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000, max_tokens: 8_192 },
      ...(options.extraModels ?? []).map((m) => ({ ...m, type: "language" as const, tags: ["tool-use"] })),
    ],
  });

  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    TERM: "xterm-256color", AI_GATEWAY_API_KEY: "synthetic-ac-key",
    FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1", FX_TEST_SKIP_ONBOARDING: "1",
    FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };

  let sessionId = "";
  let eventsPath = "";
  let seedLogBytes = 0;

  async function seedAsk(args: string[]) {
    const child = bunSpawnFx(args, {
      bin: asyncCompactionBin, cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
    });
    const timer = setTimeout(() => child.kill(), 30_000);
    try {
      const [code, stdout, stderr] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()]);
      expect(code).toBe(0);
      expect(stderr).toBe("Reading seed-notes.txt\n");
      return JSON.parse(stdout);
    } finally { clearTimeout(timer); }
  }

  async function launch(launchOpts?: {
    recordTape?: boolean;
    limitBytes?: number;
    traceScopes?: string;
    home?: string;
    root?: string;
    gateway?: { baseUrl: string; chatUrl: string };
  }) {
    const index = ++launchIndex;
    const launchRoot = launchOpts?.root ?? root;
    const launchHome = launchOpts?.home ?? home;
    const launchGw = launchOpts?.gateway ?? gateway;
    const stderr = join(launchRoot, `terminal-${index}.stderr`);
    const trace = join(launchRoot, `terminal-${index}.trace`);
    if (!launchOpts?.root) stderrPaths.push(stderr);
    lastTracePath = trace;
    const terminalEnv: Record<string, string> = {
      ...env,
      HOME: launchHome,
      TMPDIR: launchRoot,
      FX_GATEWAY_BASE_URL: launchGw.baseUrl,
      FX_GATEWAY_CHAT_URL: launchGw.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: launchGw.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${launchGw.baseUrl}/coding-agent/v1/models`,
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: launchOpts?.traceScopes ?? "input,worker,session,scroll,agent,gateway,context_compaction",
    };
    let tape: string | undefined;
    if (launchOpts?.recordTape) {
      tape = join(launchRoot, `terminal-${index}.fxtape`);
      tapes.push(tape);
      terminalEnv.FX_RECORD = tape;
      terminalEnv.FX_DEBUG_RECORD_SILENT_BANNER = "1";
    }
    const limitPrefix = launchOpts?.limitBytes !== undefined
      ? `/bin/sh -c ${shellQuote(`trap '' XFSZ; ulimit -f ${Math.ceil(launchOpts.limitBytes / shLimitBlock(launchRoot))}; exec "$0" "$@"`)} `
      : "";
    const command = `/usr/bin/env -i ${Object.entries(terminalEnv).map(([k, v]) => shellQuote(`${k}=${v}`)).join(" ")} ${limitPrefix}${shellQuote(asyncCompactionBin)} --resume ${shellQuote(sessionId)}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: launchHome, FX_SOUND: "0" }, isolated: true,
      stderrPath: stderr, width: 120, height: 40, minimumHistoryLines: 25_000, startupWaitMs: 0,
    });
    await terminal.waitForStableComposer(20_000);
    await terminal.sendLiteral("startup-input-handshake");
    await terminal.waitForText("startup-input-handshake", 5_000);
    await terminal.sendKeys("C-u");
    await terminal.waitForComposer(5_000);
    return { terminal, trace, tape, stderr };
  }

  async function close(timeoutMs = 5_000, checkStderr = true) {
    if (!terminal) return;
    expect(terminal.paneStatus()).toEqual({ dead: false, status: null });
    await terminal.sendText("/quit");
    expect(await terminal.waitForSessionEnd(timeoutMs)).toBe(true);
    const exitStatus = terminal.recordedExitStatus();
    if (exitStatus !== null) expect(exitStatus).toBe(0);
    await terminal.kill();
    terminal = undefined;
    if (checkStderr) {
      for (const path of stderrPaths) expect(readFileSync(path, "utf8")).toBe("");
    }
  }

  async function cleanup(passed: boolean) {
    if (!passed && existsSync(root)) {
      writeFileSync(join(root, "requests.json"), JSON.stringify({
        summaryMode: options.summaryMode, phase, summaries, ordinary,
        seedLogBytes, currentLogBytes: eventsPath && existsSync(eventsPath) ? statSync(eventsPath).size : 0,
        requests, paneStatus: terminal?.paneStatus(),
      }, null, 2));
      if (terminal) {
        writeFileSync(join(root, "failure.pane.txt"), await terminal.capturePane());
        writeFileSync(join(root, "failure.scrollback.ansi"), await terminal.captureFullScrollbackEscapes());
      }
      console.error(`async-compaction T4 evidence retained: ${root} (trace: ${lastTracePath}); summaries=${summaries}, ordinary=${ordinary}`);
    }
    summaryHold.dispose();
    turn3Hold.dispose();
    await terminal?.kill();
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
  }

  try {
    for (let turn = 1; turn <= 2; turn++) {
      writeFileSync(join(workspace, "seed-notes.txt"), turn === 1 ? `seed notes\n${ASYNC_SEED_TOOL_MARKER}\n` : "seed notes\n");
      const reply = await seedAsk(["ask", "--json", "--auto", ...(sessionId ? ["--resume", sessionId] : []), `Seed turn ${turn}.`]);
      if (sessionId) expect(reply.session_id).toBe(sessionId);
      else sessionId = reply.session_id;
      expect(sessionId).toBeTruthy();
      expect(ordinary).toBe(turn);
    }
    eventsPath = join(sessionDir(home, sessionId), "log.jsonl");
    seedLogBytes = statSync(eventsPath).size;
    expect(summaries).toBe(0);
    expect(checkpoints(readFileSync(eventsPath))).toBe(0);
    phase = "live";
    return {
      root, home, workspace, sessionId, gateway, env, eventsPath, seedLogBytes, launch, close, cleanup, tapes,
      releaseSummary: () => { summaryHoldReleased = true; summaryHold.release(handoff); },
      isSummaryReleased: () => summaryHoldReleased,
      durable: () => checkpoints(readFileSync(eventsPath)),
      counts: () => ({ summaries, ordinary }),
      turn3Request: () => turn3Body,
      lastRequest: () => gateway.requests.at(-1)!.body,
      traceText: (path = lastTracePath) => (existsSync(path) ? readFileSync(path, "utf8") : ""),
    };
  } catch (error) { await cleanup(false); throw error; }
}

// Phase 2 T4 real-binary TUI behavior checks for background compaction (RULES V3, V6).
test.skipIf(skipAsyncCompactionTui)(
  "[dev-experiment:async-compaction] T4 TUI shows no compacting indicator or pause during bg compaction and swap (E2, A1, A3, A5)",
  async () => {
    const f = await asyncCompactionFixture({ summaryMode: "hold" });
    let passed = false;
    try {
      const { terminal, trace, tape } = await f.launch({ recordTape: true });
      const assertNoIndicator = (pane: string) => {
        expect(pane).not.toMatch(ACTIVITY);
        expect(pane).not.toContain("Compacting");
      };

      await terminal.sendText(ASYNC_TURN3_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN3_DONE, assertNoIndicator, 20_000);
      expect(f.turn3Request()).toContain(ASYNC_SEED_TOOL_MARKER);
      await until(() => f.counts().summaries >= 1, "held background compaction request", 8_000);
      // Turn 3 completed while the background compaction summary was still held.
      expect(f.isSummaryReleased()).toBe(false);
      expect(f.durable()).toBe(0);

      f.releaseSummary();
      await until(() => f.traceText(trace).includes("event=provider_completed"), "background compaction completion", 15_000);

      await terminal.sendText(ASYNC_TURN4_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN4_DONE, assertNoIndicator, 20_000);

      const scrollback = await terminal.captureFullScrollbackEscapes();
      expect(scrollback).not.toMatch(ACTIVITY);
      expect(scrollback).not.toContain("Compacting");
      expect(f.durable()).toBe(1);
      const turn4Body = f.lastRequest();
      expect(turn4Body).toContain("INTERNAL_HANDOFF_4e12");
      expect(turn4Body).toContain(ASYNC_TURN3_DONE);
      expect(turn4Body).not.toContain(ASYNC_SEED_TOOL_MARKER);

      await f.close();
      expect(tape).toBeTruthy();
      expect(tapeHoldsText(tape!, "Compacting")).toBe(false);
      passed = true;
    } finally { await f.cleanup(passed); }
  },
  90_000,
);

test.skipIf(skipAsyncCompactionTui)(
  "[dev-experiment:async-compaction] T4 TUI close mid-job exits without waiting; cancel row is live-only between turns and persisted on open turn (E9, A7, D-2: a)",
  async () => {
    // Part (a): between-turn `/quit` while a hung bg compaction is running exits
    // promptly without waiting; under D-2: a (`BetweenTurnNoDiskWrite`), the
    // cancel row is live-only and is NOT persisted across `--resume`.
    const fIdle = await asyncCompactionFixture({ summaryMode: "hold" });
    let idlePassed = false;
    try {
      const { terminal } = await fIdle.launch();
      await terminal.sendText(ASYNC_TURN3_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN3_DONE, undefined, 20_000);
      await until(() => fIdle.counts().summaries >= 1, "held background compaction request", 8_000);
      expect(fIdle.isSummaryReleased()).toBe(false);

      // Clean `/quit` while the background summary stream never responds (RULES D6, P2).
      const quitStarted = performance.now();
      await fIdle.close(5_000);
      expect(performance.now() - quitStarted).toBeLessThan(5_000);
      expect(fIdle.isSummaryReleased()).toBe(false);
      expect(fIdle.durable()).toBe(0);

      const { terminal: reopened } = await fIdle.launch();
      const full = await readCtrlOBottom(reopened);
      expect(normalizePane(full)).not.toContain("cancelled (compaction)");
      await fIdle.close();
      idlePassed = true;
    } finally { await fIdle.cleanup(idlePassed); }

    // Part (b): open-turn `/quit` while Turn 3 and a hung bg compaction are both
    // active exits promptly and DOES persist `cancelled (compaction)` across `--resume`.
    const fOpen = await asyncCompactionFixture({ summaryMode: "hold", holdTurn3: true });
    let openPassed = false;
    try {
      const { terminal } = await fOpen.launch();
      await terminal.sendText(ASYNC_TURN3_PROMPT);
      await terminal.waitForText(/Working \(/, 10_000);
      await until(() => fOpen.counts().summaries >= 1, "held background compaction request (open turn)", 8_000);
      expect(fOpen.isSummaryReleased()).toBe(false);

      const quitStarted = performance.now();
      await fOpen.close(5_000);
      expect(performance.now() - quitStarted).toBeLessThan(5_000);
      expect(fOpen.isSummaryReleased()).toBe(false);
      expect(fOpen.durable()).toBe(0);

      const { terminal: reopened } = await fOpen.launch();
      const full = await readCtrlOBottom(reopened, (pane) => normalizePane(pane).includes("cancelled (compaction)"), 10_000);
      expect(normalizePane(full)).toContain("cancelled (compaction)");
      await fOpen.close();
      openPassed = true;
    } finally { await fOpen.cleanup(openPassed); }
  },
  120_000,
);

test.skipIf(skipAsyncCompactionTui)(
  "[dev-experiment:async-compaction] T4 TUI Ctrl+O shows not used and 401 failure without main-screen notice (A6, D2, B5, T-C)",
  async () => {
    // Part 1: 401 on background compaction stays off the main screen and appears in Ctrl+O.
    const authFixture = await asyncCompactionFixture({ summaryMode: "unauthorized" });
    let authPassed = false;
    try {
      const { terminal, trace } = await authFixture.launch();
      await terminal.sendText(ASYNC_TURN3_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN3_DONE, undefined, 20_000);
      await until(() => authFixture.counts().summaries >= 1, "background compaction 401 request", 8_000);
      await until(
        () => /event=(?:summary_transport_failed|transaction_failed)/.test(authFixture.traceText(trace)),
        "background compaction 401 failure trace",
        15_000,
      );

      const scrollback = await terminal.captureFullScrollbackEscapes();
      expect(scrollback).not.toMatch(ACTIVITY);
      expect(scrollback).not.toContain("Compacting");
      expect(scrollback).not.toMatch(/Compaction failed|Compaction was not started|Check authentication|Request failed|unauthorized|\b401\b/i);
      expect(authFixture.durable()).toBe(0);

      const ctrlO = await readCtrlOBottom(terminal, (pane) => pane.includes("unauthorized"), 10_000);
      const normalized = normalizePane(ctrlO);
      expect(normalized).toMatch(/Error · .*unauthorized.*\(compaction\)/);
      await authFixture.close();
      authPassed = true;
    } finally { await authFixture.cleanup(authPassed); }

    // Part 2: completed background compaction discarded on model switch records `not used (compaction)`.
    const discardFixture = await asyncCompactionFixture({
      summaryMode: "hold",
      extraModels: [{ id: ASYNC_ALT_MODEL, context_window: 256_000, max_tokens: 8_192 }],
    });
    let discardPassed = false;
    try {
      const { terminal, trace } = await discardFixture.launch();
      await terminal.sendText(ASYNC_TURN3_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN3_DONE, undefined, 20_000);
      await until(() => discardFixture.counts().summaries >= 1, "held background compaction request", 8_000);
      discardFixture.releaseSummary();
      await until(() => discardFixture.traceText(trace).includes("event=provider_completed"), "background compaction completion", 15_000);

      await terminal.sendText(`/model ${ASYNC_ALT_MODEL}`);
      await terminal.waitForPane((pane) => pane.includes("alt-model") && hasEmptyComposer(pane), 10_000);
      await terminal.sendText(ASYNC_TURN4_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN4_DONE, undefined, 20_000);
      expect(discardFixture.lastRequest()).not.toContain("INTERNAL_HANDOFF_4e12");
      expect(discardFixture.durable()).toBe(0);

      const ctrlO = await readCtrlOBottom(terminal, (pane) => normalizePane(pane).includes("not used (compaction)"), 10_000);
      const normalized = normalizePane(ctrlO);
      expect(normalized).toContain("not used (compaction)");
      expect(normalized).not.toContain("cancelled (compaction)");
      await discardFixture.close();
      discardPassed = true;
    } finally { await discardFixture.cleanup(discardPassed); }
  },
  120_000,
);

test.skipIf(skipAsyncCompactionTui)(
  "[dev-experiment:async-compaction] T4 TUI SessionPersistenceUncertain on bg swap shows main-screen error and stops (RULES H1, contract G1)",
  async () => {
    const f = await asyncCompactionFixture({
      summaryMode: "hold-large",
      turn4Reply: "TURN4_SHOULD_NOT_SEND",
    });
    let passed = false;
    try {
      // `session_manager/log.zig` writes `log.jsonl` through an already-open fd,
      // so `chmod` after open does not fail writes on POSIX. Match
      // `tests/e2e/sessions.test.ts`: cap file size with `ulimit -f` and ignore
      // SIGXFSZ so Turn 3 (~2 KB) and Turn 4 start (~0.5 KB) fit while the swap's
      // `compacted` line (~19 KB) fails with EFBIG -> `SessionPersistenceUncertain`.
      const { terminal, trace } = await f.launch({
        recordTape: false,
        limitBytes: f.seedLogBytes + 8 * 1024,
        traceScopes: "context_compaction,session",
      });
      await terminal.sendText(ASYNC_TURN3_PROMPT);
      await waitForTurnSettled(terminal, ASYNC_TURN3_DONE, undefined, 20_000);
      expect(normalizePane(await terminal.capturePane())).not.toContain("Couldn't save");
      await until(() => f.counts().summaries >= 1, "held background compaction request", 8_000);
      expect(f.durable()).toBe(0);

      f.releaseSummary();
      await until(() => f.traceText(trace).includes("event=provider_completed"), "background compaction completion", 15_000);

      const ordinaryBeforeTurn4 = f.counts().ordinary;
      await terminal.sendText(ASYNC_TURN4_PROMPT);
      const pane = await terminal.waitForPane(
        (text) => normalizePane(text).includes(ASYNC_UNCERTAIN_TEXT) && hasEmptyComposer(text),
        20_000,
      );
      const normalized = normalizePane(pane);
      expect(normalized).toContain(ASYNC_UNCERTAIN_TEXT);
      expect(normalized).not.toContain("TURN4_SHOULD_NOT_SEND");
      expect(f.counts().ordinary).toBe(ordinaryBeforeTurn4);
      expect(f.durable()).toBe(0);
      expect(readFileSync(f.eventsPath, "utf8").endsWith("\n")).toBe(true);

      await f.close(5_000, false);
      passed = true;
    } finally { await f.cleanup(passed); }
  },
  90_000,
);

test.skipIf(skipAsyncCompactionTui)(
  "[dev-experiment:async-compaction] T4 outside fuzz: real tmux terminal random actions during bg compaction (S8)",
  async () => {
    const OPS = [
      "type_draft",
      "send",
      "esc",
      "toggle_ctrl_o",
      "resize",
      "manual_compact",
      "switch_model",
      "quit_resume",
      "release_bg",
      "fail_bg_broken",
    ] as const;
    type TuiOp = (typeof OPS)[number];
    const SIZES = [
      [80, 24],
      [100, 30],
      [120, 40],
      [160, 50],
    ] as const;
    const OPS_PER_SEED = 10;
    const PANIC_RE = /panic:|segfault|SIGSEGV|SIGABRT|thread .* panicked|backtrace:/i;
    const startedAt = performance.now();

    expect(new Set(TUI_FUZZ_SEEDS).size).toBe(TUI_FUZZ_SEEDS.length);

    const countOcc = (haystack: string, needle: string): number => {
      if (needle.length === 0) return 0;
      let count = 0;
      let pos = 0;
      while ((pos = haystack.indexOf(needle, pos)) >= 0) {
        count += 1;
        pos += needle.length;
      }
      return count;
    };

    const stripCompacted = (raw: string): string => {
      const parsed = JSON.parse(raw) as { prompt?: Array<{ role?: string; content?: unknown }> };
      const nonSys = (parsed.prompt ?? []).filter((m) => m.role !== "system");
      return nonSys
        .filter((m) => {
          const text = JSON.stringify(m.content ?? "");
          return !text.includes("<compacted_conversation>") && !text.includes("[compacted summary]");
        })
        .map((m) => JSON.stringify(m))
        .join("\n");
    };

    const pickWeighted = (next: () => number, weights: ReadonlyArray<readonly [TuiOp, number]>): TuiOp => {
      const total = weights.reduce((acc, [, w]) => acc + w, 0);
      let r = next() * total;
      for (const [op, w] of weights) {
        r -= w;
        if (r < 0) return op;
      }
      return weights.at(-1)![0];
    };

    type HeldSummary = { id: number; release: (r: Response) => void };
    let heldSummary: HeldSummary | null = null;
    let summarySeq = 0;
    let pendingSummaryGate = Promise.withResolvers<HeldSummary>();
    let allowHoldSummary = true;
    let activeTracePath = "";
    let activeReplyTag = "TUI_INIT_OK";
    let padNextReply = false;
    let lastOrdinaryRaw = "";
    let holdNextOrdinary = false;
    let ordinaryArrivedGate = Promise.withResolvers<void>();
    let heldOrdinary: ReturnType<typeof heldFakeGatewayFinalText> | null = null;
    const padChunk = nonRepeatingText(48_000, 777, "pad alpha beta gamma delta epsilon line\n");

    const isLatestSummaryBg = (): boolean => {
      if (!allowHoldSummary || !activeTracePath || !existsSync(activeTracePath)) return false;
      const t = readFileSync(activeTracePath, "utf8");
      const starts = [...t.matchAll(/event=provider_start turn_id=(\d+) step_id=(\d+)/g)];
      const last = starts.at(-1);
      if (!last) return false;
      return t.includes(`event=bg_launch turn_id=${last[1]} step_id=${last[2]}`);
    };

    const f = await asyncCompactionFixture({
      summaryMode: "hold",
      extraModels: [{ id: ASYNC_ALT_MODEL, context_window: 128_000, max_tokens: 8_192 }],
      onSummary: () => {
        if (heldSummary === null && isLatestSummaryBg()) {
          summarySeq += 1;
          const gate = Promise.withResolvers<Response>();
          const entry: HeldSummary = { id: summarySeq, release: gate.resolve };
          heldSummary = entry;
          pendingSummaryGate.resolve(entry);
          pendingSummaryGate = Promise.withResolvers<HeldSummary>();
          return gate.promise;
        }
        return fakeGatewayFinalText(HANDOFF);
      },
      onOrdinary: (raw) => {
        lastOrdinaryRaw = raw;
        if (holdNextOrdinary) {
          holdNextOrdinary = false;
          heldOrdinary?.dispose();
          heldOrdinary = heldFakeGatewayFinalText();
          ordinaryArrivedGate.resolve();
          ordinaryArrivedGate = Promise.withResolvers<void>();
          return heldOrdinary.response;
        }
        const shouldPad = padNextReply;
        padNextReply = false;
        const text = shouldPad ? `${padChunk}\n${activeReplyTag}` : activeReplyTag;
        return fakeGatewaySse([
          { type: "text-delta", id: "answer_1", delta: text },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);
      },
    });
    const rawProxy = await startRawResetProxy(Number(new URL(f.gateway.baseUrl).port));

    const releaseSummaryCleanup = () => {
      if (heldSummary !== null) {
        heldSummary.release(new Response("cleanup", { status: 503 }));
        heldSummary = null;
      }
      if (heldOrdinary !== null) {
        heldOrdinary.dispose();
        heldOrdinary = null;
      }
    };

    const seenBrokenSet = new Set<BrokenSummaryKind>();
    let totalBgLaunches = 0;
    let allPassed = false;

    const waitForPromptVisible = (
      term: InstanceType<typeof TmuxSession>,
      draft: string | null,
      timeoutMs = 5_000,
    ): Promise<string> =>
      draft !== null
        ? term.waitForPane((p) => !p.includes("esc close") && p.includes(draft), timeoutMs)
        : term.waitForPane((p) => !p.includes("esc close") && hasEmptyComposer(p), timeoutMs);

    try {
      for (let seedIdx = 0; seedIdx < TUI_FUZZ_SEEDS.length; seedIdx += 1) {
        const seed = TUI_FUZZ_SEEDS[seedIdx]!;
        const seedHex = formatSeed(seed);
        const next = mulberry32(seed);
        const trace = new FuzzTrace(
          seed,
          "FX_SOUND=0 bun test tui-compaction-activity.test.ts -t 'real tmux terminal random actions'",
        );
        const seedRoot = join(f.root, `tui-${seedIdx}-${seedHex}`);
        const seedHome = join(seedRoot, "home");
        mkdirSync(seedRoot, { mode: 0o700 });
        cpSync(f.home, seedHome, { recursive: true });
        const logPath = join(sessionDir(seedHome, f.sessionId), "log.jsonl");

        releaseSummaryCleanup();
        const summaryStart = summarySeq;
        pendingSummaryGate = Promise.withResolvers<HeldSummary>();
        allowHoldSummary = true;
        lastOrdinaryRaw = "";
        holdNextOrdinary = false;
        padNextReply = false;

        let activeModel = FAKE_GATEWAY_MODEL;
        let activeDraft: string | null = null;
        let curSize: readonly [number, number] = [120, 40];
        let turnSeq = 0;
        let everManualCompact = false;
        let allowedCompactedNotices = 0;
        let lastPane = "";
        const sentMarkers: string[] = [];
        let seedPassed = false;

        let launched = await f.launch({
          home: seedHome,
          root: seedRoot,
          gateway: rawProxy,
          traceScopes: "context_compaction,session",
        });
        activeTracePath = launched.trace;
        trace.add(`launched session=${f.sessionId}`);

        const assertMainScreenClean = async (stepLabel: string) => {
          const status = launched.terminal.paneStatus();
          expect(status.dead, `${stepLabel}: tmux pane died status=${String(status.status)}`).toBe(false);
          const pane = await launched.terminal.capturePane();
          lastPane = pane;
          expect(pane, `${stepLabel}: panic text on screen`).not.toMatch(PANIC_RE);
          if (existsSync(launched.stderr)) {
            expect(readFileSync(launched.stderr, "utf8"), `${stepLabel}: panic text in stderr`).not.toMatch(PANIC_RE);
          }
          expect(existsSync(join(seedHome, ".fx", "diagnostics", "last-crash.jsonl")), `${stepLabel}: crash file`).toBe(false);
          // Main screen never mentions background compaction work.
          expect(pane, `${stepLabel}: background ACTIVITY shown on main screen`).not.toMatch(ACTIVITY);
          expect(pane, `${stepLabel}: Compacting shown on main screen`).not.toContain("Compacting");
          if (!everManualCompact) {
            expect(pane, `${stepLabel}: Context compacted shown without manual /compact`).not.toContain("Context compacted");
          } else {
            expect(
              countOcc(pane, "Context compacted"),
              `${stepLabel}: unexpected new Context compacted on main screen`,
            ).toBeLessThanOrEqual(allowedCompactedNotices);
          }
          // Nothing typed in the composer is lost across bg run/end/fail/resize/Ctrl+O.
          if (activeDraft !== null) {
            expect(pane, `${stepLabel}: typed draft ${activeDraft} was lost from composer`).toContain(activeDraft);
          }
          // No lost or doubled user message markers in outgoing requests.
          if (lastOrdinaryRaw && sentMarkers.length > 0) {
            const outside = stripCompacted(lastOrdinaryRaw);
            const compactedCount = existsSync(logPath)
              ? logLines(seedHome, f.sessionId).filter((l: { kind?: string }) => l.kind === "compacted").length
              : 0;
            let prevIdx = -1;
            for (const marker of sentMarkers) {
              const occ = countOcc(outside, marker);
              expect(occ, `${stepLabel}: duplicate marker ${marker} in outgoing request`).toBeLessThanOrEqual(1);
              if (occ === 1) {
                const idx = outside.indexOf(marker);
                expect(idx, `${stepLabel}: out-of-order marker ${marker}`).toBeGreaterThan(prevIdx);
                prevIdx = idx;
              } else if (compactedCount <= 1) {
                expect(lastOrdinaryRaw, `${stepLabel}: lost marker ${marker} in outgoing request`).toContain(marker);
              }
            }
          }
        };

        try {
          for (let step = 0; step < OPS_PER_SEED; step += 1) {
            let op: TuiOp;
            if (step === 0) {
              op = "send";
            } else if (activeDraft !== null) {
              // Exercise draft preservation across bg activity, resize, Ctrl+O, then send or esc.
              op = pickWeighted(next, [
                ["release_bg", heldSummary ? 3 : 0],
                ["fail_bg_broken", heldSummary ? 4 : 0],
                ["resize", 3],
                ["toggle_ctrl_o", 3],
                ["send", 3],
                ["esc", 1],
              ]);
            } else {
              op = pickWeighted(next, [
                ["type_draft", 4],
                ["send", 3],
                ["release_bg", heldSummary ? 3 : 0],
                ["fail_bg_broken", heldSummary ? 5 : 0],
                ["resize", 2],
                ["toggle_ctrl_o", 2],
                ["esc", 1],
                ["manual_compact", step >= 3 ? 1 : 0],
                ["switch_model", 1],
                ["quit_resume", step >= 2 && step <= OPS_PER_SEED - 2 ? 1 : 0],
              ]);
            }
            const stepLabel = `seed=${seedHex} step=${step} op=${op}`;

            if (op === "type_draft") {
              const token = `DRFT_${seedIdx}_${step}`;
              await launched.terminal.sendLiteral(token);
              await launched.terminal.waitForText(token, 5_000);
              activeDraft = token;
              trace.add(`step=${step} op=type_draft(${token})`);
            } else if (op === "send") {
              turnSeq += 1;
              activeReplyTag = `TANS_${seedIdx}_${turnSeq}`;
              const msg = activeDraft ?? `TMSG_${seedIdx}_${turnSeq}`;
              const gate = pendingSummaryGate.promise;
              if (everManualCompact && turnSeq % 2 === 0) padNextReply = true;
              if (activeDraft !== null) {
                activeDraft = null;
                await launched.terminal.sendKeys("Enter");
              } else {
                await launched.terminal.sendText(msg);
              }
              await waitForTurnSettled(
                launched.terminal,
                activeReplyTag,
                (pane) => {
                  expect(pane, `${stepLabel}: ACTIVITY during send`).not.toMatch(ACTIVITY);
                  expect(pane, `${stepLabel}: Compacting during send`).not.toContain("Compacting");
                },
                20_000,
              );
              sentMarkers.push(msg);
              if (step === 0 && heldSummary === null) {
                await raceDeadline(gate, 2_000);
              }
              trace.add(`step=${step} op=send(${msg}) bg=${heldSummary ? heldSummary.id : "none"}`);
            } else if (op === "esc") {
              if (activeDraft !== null) {
                await launched.terminal.sendKeys("Escape");
                const pane = await launched.terminal.waitForPane((p) => !p.includes("esc close"), 5_000);
                if (!pane.includes(activeDraft)) activeDraft = null;
                trace.add(`step=${step} op=esc(draft kept=${activeDraft !== null})`);
              } else if (next() < 0.5) {
                // Cancel an active in-flight turn while background compaction may be active.
                turnSeq += 1;
                const msg = `TESC_${seedIdx}_${turnSeq}`;
                holdNextOrdinary = true;
                const arrived = ordinaryArrivedGate.promise;
                await launched.terminal.sendText(msg);
                await raceDeadline(arrived, 5_000);
                await launched.terminal.sendKeys("Escape");
                if (heldOrdinary !== null) {
                  heldOrdinary.dispose();
                  heldOrdinary = null;
                }
                await launched.terminal.waitForPane(
                  (p) => !p.includes("esc close") && turnSettled(p),
                  15_000,
                );
                // Escape on an active turn may return the prompt or clear the composer; keep it clean.
                const afterEsc = await launched.terminal.capturePane();
                if (!hasEmptyComposer(afterEsc)) {
                  await launched.terminal.sendKeys("C-u");
                  await launched.terminal.waitForComposer(5_000);
                }
                trace.add(`step=${step} op=esc(active_turn ${msg})`);
              } else {
                await launched.terminal.sendKeys("Escape");
                await launched.terminal.waitForComposer(5_000);
                trace.add(`step=${step} op=esc(idle)`);
              }
            } else if (op === "toggle_ctrl_o") {
              await launched.terminal.sendKeys("C-o");
              const openPane = await launched.terminal.waitForText("esc close", 5_000);
              expect(openPane, `${stepLabel}: panic inside Ctrl+O`).not.toMatch(PANIC_RE);
              await launched.terminal.sendKeys("C-o");
              await waitForPromptVisible(launched.terminal, activeDraft, 5_000);
              trace.add(`step=${step} op=toggle_ctrl_o`);
            } else if (op === "resize") {
              const others = SIZES.filter(([c, r]) => c !== curSize[0] || r !== curSize[1]);
              const chosen = others[Math.floor(next() * others.length)]!;
              curSize = chosen;
              await launched.terminal.resizeWindow(chosen[0], chosen[1], 0);
              await waitForPromptVisible(launched.terminal, activeDraft, 5_000);
              trace.add(`step=${step} op=resize(${chosen[0]}x${chosen[1]})`);
            } else if (op === "manual_compact") {
              allowHoldSummary = false;
              const noticesBefore = countOcc(await launched.terminal.capturePane(), "Context compacted");
              const commitsBefore = existsSync(activeTracePath)
                ? countOcc(readFileSync(activeTracePath, "utf8"), "event=committed")
                : 0;
              await launched.terminal.sendText("/compact");
              await Promise.race([
                waitForFileMatch(
                  activeTracePath,
                  (t) => countOcc(t, "event=committed") > commitsBefore || t.includes("event=transaction_failed"),
                  10_000,
                ),
                launched.terminal.waitForPane(
                  (p) =>
                    !p.includes("Compacting") &&
                    (countOcc(p, "Context compacted") > noticesBefore ||
                      p.includes("Nothing to compact") ||
                      p.includes("nothing to compact")) &&
                    hasEmptyComposer(p),
                  10_000,
                ),
              ]);
              const committed =
                existsSync(activeTracePath) &&
                countOcc(readFileSync(activeTracePath, "utf8"), "event=committed") > commitsBefore;
              const settledPane = await launched.terminal.waitForPane(
                (p) =>
                  !p.includes("Compacting") &&
                  !p.includes("esc close") &&
                  hasEmptyComposer(p) &&
                  turnSettled(p) &&
                  (!committed || countOcc(p, "Context compacted") > noticesBefore),
                15_000,
              );
              everManualCompact = true;
              allowedCompactedNotices = Math.max(
                countOcc(settledPane, "Context compacted"),
                noticesBefore + (committed ? 1 : 0),
              );
              allowHoldSummary = true;
              trace.add(`step=${step} op=manual_compact(committed=${committed})`);
            } else if (op === "switch_model") {
              activeModel = activeModel === FAKE_GATEWAY_MODEL ? ASYNC_ALT_MODEL : FAKE_GATEWAY_MODEL;
              const label = activeModel === ASYNC_ALT_MODEL ? "alt-model" : "gpt-5";
              await launched.terminal.sendText(`/model ${activeModel}`);
              await launched.terminal.waitForPane((p) => p.includes(label) && hasEmptyComposer(p), 10_000);
              trace.add(`step=${step} op=switch_model(${activeModel})`);
            } else if (op === "quit_resume") {
              releaseSummaryCleanup();
              await f.close(5_000, false);
              assertWholeLog(logPath, stepLabel);
              launched = await f.launch({
                home: seedHome,
                root: seedRoot,
                gateway: rawProxy,
                traceScopes: "context_compaction,session",
              });
              activeTracePath = launched.trace;
              curSize = [120, 40];
              const resumedPane = await launched.terminal.capturePane();
              allowedCompactedNotices = countOcc(resumedPane, "Context compacted");
              everManualCompact = allowedCompactedNotices > 0;
              trace.add(`step=${step} op=quit_resume`);
            } else if (op === "release_bg") {
              if (heldSummary !== null) {
                const entry = heldSummary;
                heldSummary = null;
                const doneBefore = existsSync(activeTracePath)
                  ? countOcc(readFileSync(activeTracePath, "utf8"), "event=bg_done")
                  : 0;
                entry.release(fakeGatewayFinalText(HANDOFF));
                await waitForFileMatch(
                  activeTracePath,
                  (t) => countOcc(t, "event=bg_done") > doneBefore,
                  5_000,
                );
                trace.add(`step=${step} op=release_bg(id=${entry.id})`);
              } else {
                trace.add(`step=${step} op=release_bg:idle`);
              }
            } else if (op === "fail_bg_broken") {
              if (heldSummary !== null) {
                const entry = heldSummary;
                heldSummary = null;
                const kind = pickBrokenSummaryKind(next, seenBrokenSet);
                seenBrokenSet.add(kind);
                const doneBefore = existsSync(activeTracePath)
                  ? countOcc(readFileSync(activeTracePath, "utf8"), "event=bg_done")
                  : 0;
                const failBefore = existsSync(activeTracePath)
                  ? countOcc(readFileSync(activeTracePath, "utf8"), "event=summary_transport_failed")
                  : 0;
                const nextGate = pendingSummaryGate.promise;
                entry.release(buildBrokenSummaryResponse(kind, { useRawResetProxy: true }));
                await Promise.race([
                  waitForFileMatch(
                    activeTracePath,
                    (t) =>
                      countOcc(t, "event=bg_done") > doneBefore ||
                      countOcc(t, "event=summary_transport_failed") > failBefore,
                    2_000,
                  ),
                  nextGate,
                ]);
                trace.add(`step=${step} op=fail_bg_broken(${kind}, id=${entry.id})`);
              } else {
                trace.add(`step=${step} op=fail_bg_broken:idle`);
              }
            }

            await assertMainScreenClean(stepLabel);
          }

          // Clear any active draft before sending /quit, then verify log and reopen.
          if (activeDraft !== null) {
            await launched.terminal.sendKeys("C-u");
            await launched.terminal.waitForComposer(5_000);
            activeDraft = null;
          }
          releaseSummaryCleanup();
          await f.close(5_000, false);
          assertWholeLog(logPath, `seed=${seedHex} final`);

          allowHoldSummary = false;
          activeReplyTag = `TREOPEN_${seedIdx}`;
          const reopenEnv: Record<string, string> = {
            ...f.env,
            HOME: seedHome,
            TMPDIR: seedRoot,
            FX_GATEWAY_BASE_URL: rawProxy.baseUrl,
            FX_GATEWAY_CHAT_URL: rawProxy.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: rawProxy.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${rawProxy.baseUrl}/coding-agent/v1/models`,
          };
          const reopen = bunSpawnFx(
            ["ask", "--json", "--auto", "--resume", f.sessionId, "Verify TUI resume."],
            { bin: asyncCompactionBin, cwd: f.workspace, env: reopenEnv, stdin: "ignore", stdout: "pipe", stderr: "pipe" },
          );
          const timer = setTimeout(() => {
            if (reopen.pid > 1) reopen.kill("SIGKILL");
          }, 15_000);
          let code: number;
          let stdout: string;
          let stderr: string;
          try {
            [code, stdout, stderr] = await Promise.all([
              reopen.exited,
              new Response(reopen.stdout).text(),
              new Response(reopen.stderr).text(),
            ]);
          } finally {
            clearTimeout(timer);
          }
          expect(code, `seed=${seedHex}: reopen exit stderr=${stderr}`).toBe(0);
          expect(stderr, `seed=${seedHex}: reopen panic stderr=${stderr}`).not.toMatch(PANIC_RE);
          const parsed = JSON.parse(stdout.trim().split("\n").at(-1) ?? "{}") as {
            session_id?: string;
            output?: string;
            final_output?: string;
          };
          expect(parsed.session_id).toBe(f.sessionId);
          expect(parsed.output ?? parsed.final_output).toBe(activeReplyTag);
          assertWholeLog(logPath, `seed=${seedHex} post-reopen`);

          totalBgLaunches += summarySeq - summaryStart;
          seedPassed = true;
        } catch (err) {
          throw trace.wrap(
            err,
            `seedRoot=${seedRoot} trace=${activeTracePath}\nlastPane:\n${lastPane}`,
          );
        } finally {
          releaseSummaryCleanup();
          if (!seedPassed && existsSync(seedRoot)) {
            writeFileSync(join(seedRoot, "failure.pane.txt"), lastPane);
          }
          await f.close(2_000, false).catch(async () => {
            await launched.terminal.kill().catch(() => {});
          });
          if (seedPassed) rmSync(seedRoot, { recursive: true, force: true });
        }
      }

      const elapsedMs = Math.round(performance.now() - startedAt);
      console.log(
        `[tui-fuzz] seeds=${TUI_FUZZ_SEEDS.length} bgLaunches=${totalBgLaunches} brokenKinds=${seenBrokenSet.size}/${BROKEN_SUMMARY_KINDS.length} kinds=${JSON.stringify([...seenBrokenSet])} elapsedMs=${elapsedMs}`,
      );
      expect(totalBgLaunches, "expected non-vacuous bg compaction launches in TUI fuzz").toBeGreaterThanOrEqual(
        TUI_FUZZ_SEEDS.length,
      );
      allPassed = true;
    } finally {
      releaseSummaryCleanup();
      rawProxy.stop();
      await f.cleanup(allPassed);
    }
  },
  isNightlyFuzz ? 360_000 : 180_000,
);
