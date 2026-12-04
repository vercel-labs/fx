// The resumed-history fill harness shared by `tui-resume-history-fill.test.ts`
// and `tests/tla/drivers/flow_ledger/driver.ts`: it seeds a session with a
// numbered history, resumes it with a live turn, and reads what each frame
// showed from fx's own terminal tape (`FX_RECORD`).
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { replayGrids } from "./info-panel";
import { readTapeFrames } from "./render-lab/tape";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  composerContains,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  tmuxRawPasteFlags,
} from "./tmux-helpers";

export const TIMEOUT = 30_000;
export const PROMPT = "Read the three files.";
export const PROMPT_ROW = `┃ ${PROMPT}`;
export const SECOND = "Then list them.";
export const DONE = "RESUME_FILL_DONE_7d1";
/// One resumed frame's byte budget (128 KiB) plus the screen and footer.
export const FRAME_BYTES = 160 * 1024;
const LINE_FILL = "alpha beta gamma delta ".repeat(15).trimEnd();
const HISTORY_ROW = /^ {2}history line (\d{5}) /;
const SYNC_END = "\x1b[?2026l";
export const TRANSCRIPT_VIEW_HINT = "esc close · pgup/pgdn scroll";

export type Scenario = {
  lines: number;
  /// `launch` passes the prompt to `fx --resume`; `typed` sends it once the
  /// composer shows; `picker` opens the session from `fx -r` and types it.
  send: "launch" | "typed" | "picker";
  /// The turn's first step: read a file, or run a shell command that prints
  /// a line every few milliseconds, so its row replaces itself many times.
  tool?: "read" | "storm";
  /// Runs while the history is still owed, after the prompt is sent. `trace`
  /// reads fx's trace so far.
  duringFill?: (terminal: TmuxSession, trace: () => string, steps: FillSteps) => Promise<void>;
  /// Sends Esc while the turn's request waits, then a second prompt.
  escThenSecond?: boolean;
  /// Runs once every history row is written, while the turn still waits.
  afterFill?: (terminal: TmuxSession) => Promise<void>;
  /// Lowers the per-frame history budget via `FX_TEST_HISTORY_SLICE_BYTES`
  /// for tests that assert mid-fill state before sending a prompt.
  sliceBytes?: number;
  /// The fx build to run; the tape is read with this checkout's build.
  bin?: string;
};

/// Steps that need the session's own tmux server.
export type FillSteps = {
  /// The terminal turns light, or dark again on the next call, as a real one
  /// reports it: tmux answers fx's background query from the pane's style,
  /// after the theme notification.
  switchTheme: () => void;
};

let socketCounter = 0;

export async function waitFor(predicate: () => boolean, what: string, timeout = TIMEOUT * 4) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${what}.`);
}

/// The last commit owes no history row: the viewport and history offsets meet.
/// How many reset frames (a resize's one-frame replay) the trace planned, and
/// whether the newest one committed.
export function resetFrames(trace: string) {
  const parts = trace.split("transcript_transition_plan source_state=reset");
  return { planned: parts.length - 1, committed: parts.at(-1)!.includes("transcript_transition_commit") };
}

export function historyWritten(trace: string): boolean {
  const commits = [...trace.matchAll(/transcript_transition_commit state=stable start=\d+ visual_offset=(\d+) history_visual_offset=(\d+)/g)];
  const last = commits.at(-1);
  return last !== undefined && last[1] === last[2];
}

export function scrollbackFacts(scrollback: string, lines: number) {
  const numbers: number[] = [];
  for (const row of scrollback.split("\n")) {
    const match = HISTORY_ROW.exec(row);
    if (match) numbers.push(Number(match[1]));
  }
  const seen = new Set(numbers);
  const missing: number[] = [];
  for (let n = 1; n <= lines && missing.length < 5; n++) if (!seen.has(n)) missing.push(n);
  let outOfOrder = 0;
  for (let i = 1; i < numbers.length; i++) if (numbers[i]! <= numbers[i - 1]!) outOfOrder++;
  return { history_rows: numbers.length, repeats: numbers.length - seen.size, out_of_order: outOfOrder, first_missing: missing };
}

/// What each complete frame showed, from the first frame that showed the
/// prompt row until the reply: the frames without it, and the largest write.
export function frameFacts(tapePath: string, framesRoot: string) {
  const writes = readTapeFrames(tapePath, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1);
  const largestWrite = writes.reduce((most, write) => Math.max(most, write.payload.length), 0);
  let grids: Map<number, string[]>;
  try {
    grids = replayGrids(FX_BIN, tapePath, framesRoot);
  } catch (err) {
    // fx's terminal engine refuses one synchronized update over 1 MiB, so a
    // frame that large leaves no screens to check; its size is the fact.
    return { shown: false, hidden: -1, first_hidden: `replay refused: ${String(err).slice(0, 200)}`, largest_write: largestWrite };
  }
  let shown = false;
  let ended = false;
  let hidden = 0;
  let firstHidden = "";
  let largest = 0;
  for (const write of writes) {
    largest = Math.max(largest, write.payload.length);
    if (!write.payload.toString("latin1").includes(SYNC_END)) continue;
    const grid = grids.get(write.index) ?? [];
    if (grid.some((row) => row.includes(DONE))) ended = true;
    // Ctrl+O's transcript view covers the live view on purpose.
    if (grid.some((row) => row.includes(TRANSCRIPT_VIEW_HINT))) continue;
    const hasPrompt = grid.some((row) => row.trimEnd() === PROMPT_ROW);
    if (hasPrompt) shown = true;
    else if (shown && !ended) {
      hidden++;
      if (!firstHidden) firstHidden = grid.filter((row) => row.trim()).slice(-6).join(" | ");
    }
  }
  return { shown, hidden, first_hidden: firstHidden, largest_write: largest };
}

export async function resumeWithLiveTurn(scenario: Scenario) {
  const root = mkdtempSync(join(tmpdir(), "fx-resume-fill-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  writeFileSync(join(workspace, "a.txt"), "alpha\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false }));
  const history = Array.from({ length: scenario.lines }, (_, i) => `history line ${String(i + 1).padStart(5, "0")} ${LINE_FILL}`);
  const bin = scenario.bin ?? FX_BIN;
  const hold = heldFakeGatewayFinalText();
  let seeding = true;
  let steps = 0;
  let held = false;
  const gateway = startDynamicFakeGateway((raw) => {
    if (seeding) {
      if (!raw.includes('"seed-read"')) return fakeGatewayToolCall("seed-read", "read_file", { path: "seed-notes.txt" });
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: `${history.join("\n")}\nSEED_DONE` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    steps++;
    if (steps === 1) {
      return scenario.tool === "storm"
        ? fakeShellRun("storm", "i=0; while [ $i -lt 300 ]; do i=$((i+1)); echo storm $i; sleep 0.005; done")
        : fakeGatewayToolCall("read_a", "read_file", { path: "a.txt" });
    }
    if (steps === 2) {
      held = true;
      return hold.response;
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_2", delta: DONE },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 8_000_000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root, TERM: "xterm-256color",
    AI_GATEWAY_API_KEY: "fake-resume-fill-key", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "full-access",
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  const tracePath = join(root, "resume.trace");
  const tapePath = join(root, "resume.fxtape");
  const stderrPath = join(root, "resume.stderr");
  writeFileSync(tracePath, "");
  let terminal: TmuxSession | undefined;
  let passed = false;
  try {
    const seed = Bun.spawn([bin, "ask", "--json", "--auto", "Seed one turn."], { cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const [code, out] = await Promise.all([seed.exited, new Response(seed.stdout).text()]);
    if (code !== 0) throw new Error(`Seeding the session exited with ${code}.`);
    seeding = false;
    const sessionId = JSON.parse(out).session_id;
    const terminalEnv = {
      ...env,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: process.env.FX_RESUME_FILL_TRACE_SCOPES ?? "scroll,input,session",
      FX_RECORD: tapePath,
      ...(scenario.sliceBytes !== undefined ? { FX_TEST_HISTORY_SLICE_BYTES: String(scenario.sliceBytes) } : {}),
    };
    const args = scenario.send === "picker"
      ? " -r"
      : ` --resume ${shellQuote(sessionId)}${scenario.send === "launch" ? ` ${shellQuote(PROMPT)}` : ""}`;
    const command = `/usr/bin/env -i ${Object.entries(terminalEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(bin)}${args}`;
    const socketName = `fx-resume-fill-${process.pid}-${++socketCounter}-${Date.now()}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true, socketName,
      width: 100, height: 40, startupWaitMs: 0, minimumHistoryLines: scenario.lines * 5 + 5000, stderrPath,
    });
    const trace = () => readFileSync(tracePath, "utf8");
    if (scenario.send === "picker") {
      await terminal.waitForText("enter resume", TIMEOUT);
      await terminal.sendKeys("Enter");
      // The picker's own frames commit at offset 0; wait for the session's.
      await waitFor(() => /transcript_transition_commit state=stable start=\d+ visual_offset=[1-9]/.test(trace()), "the opened session's first frame", TIMEOUT);
    }
    if (scenario.send !== "launch") {
      await terminal.waitForComposer(TIMEOUT);
      // The prompt must land while the history is still owed.
      if (historyWritten(trace())) throw new Error("The history was written before the prompt could land in it.");
      await terminal.sendText(PROMPT);
    }
    const session = terminal;
    let light = false;
    await scenario.duringFill?.(terminal, trace, {
      switchTheme: () => {
        light = !light;
        const tmux = (args: string[], input?: Buffer) =>
          execFileSync("tmux", ["-L", socketName, ...args], { input, stdio: ["pipe", "pipe", "pipe"] });
        tmux(["set-option", "-p", "-t", session.name, "window-style", light ? "bg=#ffffff" : "bg=#000000"]);
        const buffer = `${session.name}-theme`;
        tmux(["load-buffer", "-b", buffer, "-"], Buffer.from(light ? "\x1b[?997;2n" : "\x1b[?997;1n"));
        tmux(["paste-buffer", ...tmuxRawPasteFlags(), "-d", "-b", buffer, "-t", session.name]);
      },
    });
    await waitFor(() => held, "the turn's request");
    if (scenario.escThenSecond) {
      // The first Esc arms the stop and the second stops the turn. Typing
      // before fx reads the second Esc would join it and the first letter
      // into Alt+letter, so wait for fx's own record of the stop.
      const stops = () => trace().split("[input] cancel active operation").length - 1;
      const stopsBefore = stops();
      await terminal.sendKeys("Escape");
      await terminal.waitForText("esc again to interrupt", TIMEOUT);
      await terminal.sendKeys("Escape");
      await waitFor(() => stops() > stopsBefore, "Esc to stop the turn", TIMEOUT);
      await terminal.waitForComposer(TIMEOUT);
      await terminal.sendText(SECOND);
    }
    await waitFor(() => historyWritten(trace()), "every history row in scrollback");
    await scenario.afterFill?.(terminal);
    hold.release(DONE);
    await terminal.waitForReplyAndTurnEnd(DONE, TIMEOUT * 2);
    const scrollback = await terminal.captureFullScrollback();
    if (process.env.FX_RESUME_FILL_KEEP) writeFileSync(join(root, "scrollback.txt"), scrollback);
    await terminal.kill();
    terminal = undefined;
    const frames = frameFacts(tapePath, join(root, "frames"));
    const stderr = readFileSync(stderrPath, "utf8");
    if (stderr !== "") throw new Error(`fx wrote to stderr: ${stderr.slice(0, 400)}`);
    passed = true;
    return {
      scrollback: scrollbackFacts(scrollback, scenario.lines),
      prompt_rows: scrollback.split("\n").filter((row) => row.trimEnd() === PROMPT_ROW).length,
      second_rows: scrollback.split("\n").filter((row) => row.trimEnd() === `┃ ${SECOND}`).length,
      frames,
    };
  } finally {
    if (!passed) {
      if (terminal) writeFileSync(join(root, "failure.pane.txt"), await terminal.capturePane());
      console.error(`resume fill evidence kept: ${root}; steps=${steps} held=${held}`);
    }
    hold.dispose();
    await terminal?.kill();
    gateway.stop();
    if (passed && !process.env.FX_RESUME_FILL_KEEP) rmSync(root, { recursive: true, force: true });
    else if (passed) console.error(`resume fill evidence kept: ${root}`);
  }
}

/// Resizes the terminal narrow and wide and back, and after each resize
/// times how long a typed key takes to show in the composer.
export async function measureResizes(terminal: TmuxSession, sizes: Array<[number, number]>) {
  const keyMs: number[] = [];
  for (const [width, height] of sizes) {
    const start = performance.now();
    await terminal.resizeWindow(width, height);
    await terminal.sendLiteral("z");
    while (!composerContains(await terminal.capturePane(), "z")) {
      if (performance.now() - start > TIMEOUT * 2) throw new Error(`The key after a resize to ${width}x${height} never showed.`);
      await Bun.sleep(5);
    }
    keyMs.push(Math.round(performance.now() - start));
    await terminal.sendKeys("BSpace");
    await terminal.waitForComposer(TIMEOUT);
  }
  const sorted = [...keyMs].sort((a, b) => a - b);
  return { key_ms: keyMs, key_p50: sorted[Math.floor(sorted.length / 2)], key_max: sorted.at(-1) };
}

