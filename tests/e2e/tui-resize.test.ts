/**
 * Resize cases deliver SIGWINCH through tmux and locate the inline footer by
 * structure, not by absolute terminal row.
 */
import { afterEach, describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { FX_BIN, fxChildEnv, makeSkillFixtureRoot } from "../evals/eval-helpers";
import { createHeldSseStream, gatewayStreamedCall, sseData } from "./fixtures/tool-stream-parity";
import {
  HELP_COMMAND_COUNT,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  paneExitMatches,
  startFakeGateway,
  startDynamicFakeGateway,
  TmuxSession,
  tmux,
  tmuxArgv,
  tmuxAvailable,
  tmuxRawPasteFlags,
  tmuxShellCommand,
  nonRepeatingText,
  shellQuote,
  shellWord,
} from "./tmux-helpers";
import {
  findActiveFileApprovalBlock,
  findFooterBlocks,
  isDividerRow,
  isInputRow,
  type FooterBlock,
  catalogMenuItemCount,
} from "./tui-render-assertions";
import { readTapeFrames, readWholeStdoutFrames, readWholeTape } from "./render-lab/tape";
import { logLines, onlySessionId, parseCompleteJsonlLines, sessionDir } from "./saved-sessions";
import { bunSpawnFxSync, execFxSync } from "./fx-spawn";
import { waitForCondition, waitForFileState } from "./fixtures/shared-helpers";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;
const TEST_TEARDOWN_HEADROOM_MS = 1_000;
const SELECTED_COMPLETION_SGR = "\x1b[1m\x1b[38;5;255m";
const FILE_APPROVAL_QUESTION = "Apply this change?";
const LARGE_SKILL_COUNT = 85;
const LARGE_SKILL_TIMEOUT = 180_000;
const RAPID_SKILL_COUNT = 4;
const RAPID_SKILL_TIMEOUT = 600_000;
const MINIMUM_RESIZE_HISTORY_LINES = 2_000;
const KEEP_LARGE_SKILL_ARTIFACTS =
  process.env.FX_TUI_RESIZE_KEEP_ARTIFACTS === "1";

let session: TmuxSession | null = null;
const tempDirs: string[] = [];
const gateways: Array<{ stop(): void }> = [];

type TmuxCreateOptions = NonNullable<Parameters<typeof TmuxSession.create>[0]>;

async function createResizeSession(
  opts: TmuxCreateOptions = {},
): Promise<TmuxSession> {
  const env = { ...opts.env };
  let home = env.HOME;
  if (!home) {
    const root = mkdtempSync(join(tmpdir(), "fx-resize-home-"));
    tempDirs.push(root);
    home = join(root, "home");
    env.HOME = home;
  }

  const settingsPath = join(home, ".fx", "settings.json");
  mkdirSync(join(home, ".fx"), { recursive: true });
  const settings = existsSync(settingsPath)
    ? JSON.parse(readFileSync(settingsPath, "utf8")) as Record<string, unknown>
    : {};
  writeFileSync(settingsPath, JSON.stringify(settings));

  return TmuxSession.create({ ...opts, env });
}

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function launchAt(
  cols: number,
  rows: number,
  opts?: { stderrPath?: string },
): Promise<TmuxSession> {
  const s = await createResizeSession({ width: cols, height: rows, ...opts });
  await s.waitForComposer(10_000);
  return s;
}

function createStderrPath(label: string): string {
  const dir = mkdtempSync(join(tmpdir(), `fx-resize-${label}-`));
  tempDirs.push(dir);
  return join(dir, "stderr.txt");
}

async function launchRecordedSurfaceSession(
  label: string,
  width: number,
  height: number,
  extraEnv: Record<string, string | undefined> = {},
): Promise<{
  active: TmuxSession;
  stderrPath: string;
}> {
  const root = realpathSync(
    mkdtempSync(join(tmpdir(), `fx-footer-surface-${label}-`)),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "AGENTS.md"), "# Test workspace\n");
  writeFileSync(stderrPath, "");
  tempDirs.push(root);

  const active = await createResizeSession({
    cmd: shellQuote(FX_BIN),
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_RECORD: join(root, "session.fxtape"),
      FX_RECORD_INPUT: "1",
      NO_COLOR: "1",
      ...extraEnv,
    },
    width,
    height,
    stderrPath,
  });
  await active.waitForComposer(10_000);
  return { active, stderrPath };
}

function expectEmptyStderr(path: string): void {
  expect(readFileSync(path, "utf8")).toBe("");
}

/** A cell's style: its colors as `38;`/`48;` parameters without the introducer, such as `2;255;0;0`, empty for the default, plus bold, dim, and italic flags. */
type CellStyle = { fg: string; bg: string; bold: boolean; dim?: boolean; italic?: boolean };
type StyledCell = { ch: string; style: CellStyle };

/** Applies one SGR's parameters, in the forms tmux's `capture-pane -e` writes, to `style`. */
function applyCapturedSgr(style: CellStyle, params: string): CellStyle {
  const next = { ...style };
  const parts = params === "" ? ["0"] : params.split(";");
  for (let index = 0; index < parts.length; index++) {
    const part = parts[index]!;
    if (part.includes(":")) continue;
    const code = Number(part);
    if (code === 0) {
      next.fg = "";
      next.bg = "";
      next.bold = false;
      next.dim = false;
      next.italic = false;
    } else if (code === 1) next.bold = true;
    else if (code === 2) next.dim = true;
    else if (code === 3) next.italic = true;
    else if (code === 22) {
      next.bold = false;
      next.dim = false;
    } else if (code === 23) next.italic = false;
    else if (code === 39) next.fg = "";
    else if (code === 49) next.bg = "";
    else if ((code >= 30 && code <= 37) || (code >= 90 && code <= 97)) next.fg = part;
    else if ((code >= 40 && code <= 47) || (code >= 100 && code <= 107)) next.bg = part;
    else if (code === 38 || code === 48) {
      const width = parts[index + 1] === "5" ? 2 : 4;
      const value = parts.slice(index + 1, index + 1 + width).join(";");
      if (code === 38) next.fg = value;
      else next.bg = value;
      index += width;
    }
  }
  return next;
}

/** Each row of a pane as `capture-pane -e` writes it, with the style of each character. */
function styledRows(escapes: string): StyledCell[][] {
  let style: CellStyle = { fg: "", bg: "", bold: false, dim: false, italic: false };
  return escapes.split("\n").map((line) => {
    const row: StyledCell[] = [];
    let index = 0;
    while (index < line.length) {
      if (line[index] === "\x1b") {
        const rest = line.slice(index);
        const sgr = /^\x1b\[([0-9;:]*)m/.exec(rest);
        // An OSC, any other CSI, and every other ECMA-35 escape, such as
        // ESC 7 or ESC ( B, go whole, so no byte of one is left as a cell.
        const other = sgr ?? /^\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/.exec(rest) ??
          /^\x1b\[[0-?]*[ -/]*[@-~]/.exec(rest) ?? /^\x1b[ -/]*[0-~]/.exec(rest);
        if (sgr) style = applyCapturedSgr(style, sgr[1]!);
        index += other ? other[0].length : 1;
        continue;
      }
      row.push({ ch: line[index]!, style });
      index += 1;
    }
    return row;
  });
}

/** The style of the first character of `word` on the pane, or null when it is not there. */
function styleOfWord(escapes: string, word: string): CellStyle | null {
  for (const row of styledRows(escapes)) {
    const at = row.map((cell) => cell.ch).join("").indexOf(word);
    if (at >= 0) return row[at]!.style;
  }
  return null;
}

function sameStyle(got: CellStyle | null, want: CellStyle): boolean {
  return (
    got !== null &&
    got.fg === want.fg &&
    got.bg === want.bg &&
    got.bold === want.bold &&
    (want.dim === undefined || Boolean(got.dim) === want.dim) &&
    (want.italic === undefined || Boolean(got.italic) === want.italic)
  );
}

test("styledRows leaves no byte of ESC 7, ESC ( B, or another CSI", () => {
  const rows = styledRows("\x1b[1mab\x1b7c\x1b(Bd\x1b[2 qe\x1b[?25lf");
  expect(rows.map((cells) => cells.map((cell) => cell.ch).join(""))).toEqual(["abcdef"]);
  expect(rows[0]!.every((cell) => cell.style.bold)).toBe(true);
});

/**
 * Checks every cell of the span of words `<prefix>01` to `<prefix><count>`:
 * on each row, from the span's first word there to its last, every cell has
 * the style `want`.
 */
function expectWordCells(escapes: string, prefix: string, count: number, want: CellStyle): void {
  let found = 0;
  for (const row of styledRows(escapes)) {
    const text = row.map((cell) => cell.ch).join("");
    const words = [...text.matchAll(new RegExp(`${prefix}\\d\\d`, "g"))];
    if (words.length === 0) continue;
    found += words.length;
    const first = words[0]!.index!;
    const last = words[words.length - 1]!.index! + prefix.length + 2;
    for (let col = first; col < last; col++) {
      const cell = row[col]!;
      if (!sameStyle(cell.style, want)) {
        throw new Error(
          `${prefix} cell ${col} '${cell.ch}' in "${text.trimEnd()}" has ${JSON.stringify(cell.style)}, want ${JSON.stringify(want)}`,
        );
      }
    }
  }
  expect(found).toBe(count);
}

/** `<prefix>01 <prefix>02 ...` up to `count` words. */
function numberedWords(prefix: string, count: number): string {
  return Array.from({ length: count }, (_, index) => `${prefix}${String(index + 1).padStart(2, "0")}`).join(" ");
}

/** The pane's escapes once `ready` holds for them and two captures in a row agree. */
async function waitForStableEscapes(
  active: TmuxSession,
  ready: (escapes: string) => boolean,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let previous = "";
  while (Date.now() < deadline) {
    const escapes = await active.capturePaneEscapes();
    if (ready(escapes) && escapes === previous) return escapes;
    previous = escapes;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for a settled pane.\nLast pane:\n${previous}`);
}

function countOccurrences(value: string, needle: string): number {
  let count = 0;
  let offset = 0;
  while (true) {
    const next = value.indexOf(needle, offset);
    if (next < 0) return count;
    count += 1;
    offset = next + needle.length;
  }
}

function gatedResizeResponse(
  first: string,
  second: string,
  final: string,
): {
  response: () => Response;
  releaseSecond(): void;
  releaseFinal(): void;
} {
  const encoder = new TextEncoder();
  let releaseSecond!: () => void;
  let releaseFinal!: () => void;
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  const secondGate = new Promise<void>((resolve) => {
    releaseSecond = resolve;
  });
  const finalGate = new Promise<void>((resolve) => {
    releaseFinal = resolve;
  });
  const event = (delta: string) =>
    encoder.encode(
      `data: ${JSON.stringify({
        type: "text-delta",
        id: "resize-stream",
        delta,
      })}\n\n`,
    );
  const sendJson = (controller: ReadableStreamDefaultController<Uint8Array>, value: object) => {
    controller.enqueue(encoder.encode(`data: ${JSON.stringify(value)}\n\n`));
  };

  return {
    response: () =>
      new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            sendJson(controller, { type: "text-start", id: "resize-stream" });
            controller.enqueue(event(first));
            timer = setInterval(() => {
              if (!closed) controller.enqueue(encoder.encode(": gated-resize-hold\n\n"));
            }, 50);
            void secondGate.then(() => {
              controller.enqueue(event(second));
              return finalGate;
            }).then(() => {
              closed = true;
              if (timer) clearInterval(timer);
              controller.enqueue(event(final));
              sendJson(controller, { type: "text-end", id: "resize-stream" });
              controller.enqueue(
                encoder.encode(
                  `data: ${JSON.stringify({
                    type: "finish",
                    finishReason: { unified: "stop", raw: "stop" },
                    usage: {
                      inputTokens: { total: 1 },
                      outputTokens: { total: 3 },
                    },
                  })}\n\ndata: [DONE]\n\n`,
                ),
              );
              controller.close();
            });
          },
          cancel() {
            closed = true;
            if (timer) clearInterval(timer);
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      ),
    releaseSecond,
    releaseFinal,
  };
}

function semanticMarkerRows(
  scrollback: string,
  markers: readonly string[],
): number[] {
  return markers.map((marker) => {
    const rows = scrollback
      .split("\n")
      .flatMap((line, row) => line.includes(marker) ? [row] : []);
    expect(rows).toHaveLength(1);
    return rows[0]!;
  });
}

function expectOrderedMarkersWithoutBlankHole(
  scrollback: string,
  markers: readonly string[],
): void {
  const lines = scrollback.split("\n");
  const rows = semanticMarkerRows(scrollback, markers);
  for (let index = 1; index < rows.length; index++) {
    expect(rows[index]).toBeGreaterThan(rows[index - 1]!);
    for (let row = rows[index - 1]! + 1; row < rows[index]!; row++) {
      expect(lines[row]!.trim().length).toBeGreaterThan(0);
    }
  }
}

function isSlashCommandRow(line: string): boolean {
  const visible = line
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .trimStart();
  return visible.startsWith("/");
}

function selectedSlashRow(escapes: string): string | null {
  const rows = escapes
    .split("\n")
    .filter(isSlashCommandRow);
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const line = rows[index]!;
    if (line.includes(SELECTED_COMPLETION_SGR)) {
      return line;
    }
  }
  return null;
}

test("selected slash row ignores the welcome header help hint", () => {
  const header = `${SELECTED_COMPLETION_SGR}𝒇x\x1b[0m\x1b[38;5;245m v0.3.27 · Run /help for commands`;
  const command = `${SELECTED_COMPLETION_SGR}  /clear\x1b[38;5;245m start a fresh session and keep background processes`;

  expect(selectedSlashRow(`${header}\n${command}`)).toBe(command);
});

async function waitForSelectedSlashLabel(
  active: TmuxSession,
  label: string,
  timeoutMs = 10_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let last: string | null = null;
  while (Date.now() < deadline) {
    last = selectedSlashRow(await active.capturePaneEscapes());
    if (last?.includes(label)) return last;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(
    `Timed out waiting for selected slash label ${label}; last=${last}`,
  );
}

function readTraceLines(path: string): string[] {
  return existsSync(path) ? readFileSync(path, "utf8").split("\n") : [];
}

type TraceAttempt = {
  beginIndex: number;
  endIndex: number;
  beginLine: string;
  lines: Array<{ index: number; text: string }>;
};

type ResizeCycle = {
  applyIndex: number;
  applyLine: string;
  cursorIndex: number;
  cursorLine: string;
  oldSize: { cols: number; rows: number };
  newSize: { cols: number; rows: number };
  historyRowDelta: number;
  attempt: TraceAttempt;
};

function committedTraceAttempts(path: string): TraceAttempt[] {
  const attempts: TraceAttempt[] = [];
  let current:
    | {
      beginIndex: number;
      beginLine: string;
      lines: Array<{ index: number; text: string }>;
    }
    | null = null;

  for (const [index, text] of readTraceLines(path).entries()) {
    if (text.includes("[frame_schedule] attempt_begin ")) {
      current = {
        beginIndex: index,
        beginLine: text,
        lines: [{ index, text }],
      };
      continue;
    }
    if (!current) continue;
    current.lines.push({ index, text });
    if (text.includes("[frame_schedule] attempt_end outcome=committed")) {
      attempts.push({
        ...current,
        endIndex: index,
      });
      current = null;
    } else if (text.includes("[frame_schedule] attempt_restore ")) {
      current = null;
    }
  }
  return attempts;
}

function terminalSizeTraceField(
  line: string,
  field: string,
): { cols: number; rows: number } {
  const match = line.match(new RegExp(`(?:^|\\s)${field}=(\\d+)x(\\d+)`));
  if (!match?.[1] || !match[2]) {
    throw new Error(`Missing terminal size trace field ${field}: ${line}`);
  }
  return {
    cols: Number.parseInt(match[1], 10),
    rows: Number.parseInt(match[2], 10),
  };
}

function signedTraceField(line: string, field: string): number {
  const match = line.match(new RegExp(`(?:^|\\s)${field}=(-?\\d+)`));
  if (!match?.[1]) {
    throw new Error(`Missing signed trace field ${field}: ${line}`);
  }
  return Number.parseInt(match[1], 10);
}

function committedResizeCycles(path: string): ResizeCycle[] {
  const lines = readTraceLines(path);
  const attempts = committedTraceAttempts(path);
  const cycles: ResizeCycle[] = [];
  let lastApplyIndex = -1;
  for (const attempt of attempts) {
    if (!attemptHasReason(attempt, "resize")) continue;
    let applyIndex = -1;
    for (let index = attempt.beginIndex - 1; index > lastApplyIndex; index--) {
      if (lines[index]?.includes("[resize] apply ")) {
        applyIndex = index;
        break;
      }
    }
    if (applyIndex < 0) continue;
    let cursorIndex = -1;
    for (let index = applyIndex + 1; index < attempt.beginIndex; index++) {
      if (lines[index]?.includes("[resize] cursor_measure ")) {
        cursorIndex = index;
        break;
      }
    }
    for (let index = applyIndex - 1; cursorIndex < 0 && index > lastApplyIndex; index--) {
      if (lines[index]?.includes("[resize] cursor_measure ")) {
        cursorIndex = index;
        break;
      }
    }
    if (cursorIndex < 0) continue;
    const applyLine = lines[applyIndex]!;
    const cursorLine = lines[cursorIndex]!;
    if (!cursorLine.includes("valid=true")) continue;
    let committedAttempt = attempt;
    if (applyLine.includes("settled=false")) {
      const settledApplyIndex = lines.findIndex(
        (line, index) =>
          index > attempt.endIndex &&
          line.includes("[resize] apply ") &&
          line.includes("settled=true"),
      );
      const settledAttempt = attempts.find(
        (candidate) =>
          settledApplyIndex >= 0 &&
          candidate.beginIndex > settledApplyIndex &&
          attemptHasReason(candidate, "resize"),
      );
      if (!settledAttempt) continue;
      committedAttempt = settledAttempt;
    }
    cycles.push({
      applyIndex,
      applyLine,
      cursorIndex,
      cursorLine,
      oldSize: terminalSizeTraceField(applyLine, "old"),
      newSize: terminalSizeTraceField(applyLine, "new"),
      historyRowDelta: signedTraceField(cursorLine, "history_row_delta"),
      attempt: committedAttempt,
    });
    lastApplyIndex = applyIndex;
  }
  return cycles;
}

async function waitForResizeCycle(
  tracePath: string,
  afterLine: number,
  predicate: (cycle: ResizeCycle) => boolean,
  timeoutMs = 45_000,
): Promise<ResizeCycle> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const cycle = committedResizeCycles(tracePath).find(
      (candidate) => candidate.applyIndex > afterLine && predicate(candidate),
    );
    if (cycle) return cycle;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for resize cycle after line ${afterLine}.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

async function waitForResizeCycles(
  tracePath: string,
  afterLine: number,
  timeoutMs = 45_000,
): Promise<ResizeCycle[]> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const cycles = committedResizeCycles(tracePath).filter(
      (cycle) => cycle.applyIndex > afterLine,
    );
    const shrink = cycles.find((cycle) =>
      cycle.oldSize.cols === 120 &&
      cycle.oldSize.rows === 34 &&
      cycle.newSize.cols === 70 &&
      cycle.newSize.rows === 24
    );
    const grow = cycles.find((cycle) =>
      cycle.oldSize.cols === 70 &&
      cycle.oldSize.rows === 24 &&
      cycle.newSize.cols === 120 &&
      cycle.newSize.rows === 34
    );
    if (shrink && grow) return [shrink, grow];
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for shrink/grow resize cycles after line ${afterLine}.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

function attemptLine(attempt: TraceAttempt, needle: string): string | undefined {
  return attempt.lines.find(({ text }) => text.includes(needle))?.text;
}

function attemptHasReason(attempt: TraceAttempt, reason: string): boolean {
  const match = attempt.beginLine.match(/(?:^|\s)reasons=([^\s]+)/);
  return match?.[1]?.split(",").includes(reason) === true;
}

async function waitForCommittedTraceAttempt(
  tracePath: string,
  afterLine: number,
  predicate: (attempt: TraceAttempt) => boolean,
  timeoutMs = 45_000,
): Promise<TraceAttempt> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const found = committedTraceAttempts(tracePath).find((attempt) =>
      attempt.beginIndex > afterLine && predicate(attempt)
    );
    if (found) return found;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for committed trace attempt after line ${afterLine}.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

function numericTraceField(line: string, field: string): number {
  const match = line.match(new RegExp(`(?:^|\\s)${field}=(\\d+)`));
  if (!match?.[1]) {
    throw new Error(`Missing numeric trace field ${field}: ${line}`);
  }
  return Number.parseInt(match[1], 10);
}

async function waitForLiveScrollbackText(
  s: TmuxSession,
  needle: string,
  timeoutMs = 30_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let last = "";
  while (Date.now() < deadline) {
    const status = s.paneStatus();
    if (status.dead) {
      throw new Error(
        `fx exited with status ${status.status} while waiting for ${JSON.stringify(needle)}.\nScrollback:\n${last}`,
      );
    }
    last = await s.captureFullScrollback();
    if (last.includes(needle)) return last;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for ${JSON.stringify(needle)}.\nScrollback:\n${last}`,
  );
}

async function waitForScrollbackWithoutText(
  s: TmuxSession,
  needle: string,
  timeoutMs = 10_000,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let last = "";
  while (Date.now() < deadline) {
    last = await s.captureFullScrollback();
    if (!last.includes(needle)) return last;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for scrollback to clear ${JSON.stringify(needle)}.\nScrollback:\n${last}`,
  );
}

async function waitForSettledFooter(
  s: TmuxSession,
  timeoutMs = 10_000,
): Promise<string[]> {
  const deadline = Date.now() + timeoutMs;
  let last: string[] = [];
  while (Date.now() < deadline) {
    last = await s.capturePaneGrid();
    if (findFooter(last) !== null) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Timed out waiting for settled footer.\n${last.join("\n")}`);
}

async function waitForSkillsMenuGrid(
  s: TmuxSession,
  count: number,
  timeoutMs = 30_000,
): Promise<string[]> {
  const deadline = Date.now() + timeoutMs;
  let last: string[] = [];
  while (Date.now() < deadline) {
    last = await s.capturePaneGrid();
    const text = last.join("\n");
    if (catalogMenuItemCount(last, "Skills") === count && findInlineSkillsPicker(last) !== null) {
      return last;
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for skills menu with ${count} entries.\n${last.join("\n")}`,
  );
}

function expectSkillsMenuGrid(
  grid: string[],
  count: number,
  names: string[],
): void {
  const text = grid.join("\n");
  expect(catalogMenuItemCount(grid, "Skills")).toBe(count);
  // The title shows only the active source; Tab moves through the rest.
  expect(text).toContain("Skills   < All >");
  expect(text).toContain("fx · Global");
  expect(names.some((name) => text.includes(name))).toBe(true);
  expect(text).not.toContain("Visible skills (");
  expect(findInlineSkillsPicker(grid)).not.toBeNull();
  expect(grid.filter(isInputRow)).toHaveLength(1);
}

function expectNoTranscriptSkillInventory(scrollback: string): void {
  expect(scrollback).not.toContain("Visible skills (");
}

function globalTmuxOptions(): { server: string; window: string } {
  return {
    server: tmux(["show-options", "-g"], {
      encoding: "utf8",
      stdio: "pipe",
    }),
    window: tmux(["show-options", "-gw"], {
      encoding: "utf8",
      stdio: "pipe",
    }),
  };
}

function matchingTestSessions(): string[] {
  const prefix = `fx-test-${process.pid}-`;
  try {
    return tmux(
      ["list-sessions", "-F", "#{session_name}"],
      { encoding: "utf8", stdio: "pipe" },
    )
      .split("\n")
      .filter((name) => name.startsWith(prefix))
      .sort();
  } catch {
    return [];
  }
}

type LargeSkillFixture = {
  root: string;
  home: string;
  workspace: string;
  names: string[];
};

function createSkillFixture(
  attempt: number,
  count: number,
  _rootLabel: string,
  descriptionPaddingRows = 0,
): LargeSkillFixture {
  const root = makeSkillFixtureRoot();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skillsRoot = join(home, ".fx", "skills");
  mkdirSync(skillsRoot, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);

  const fixtures = Array.from({ length: count }, (_, index) => {
    const suffix = String(index).padStart(3, "0");
    const attemptSuffix = String(attempt).padStart(3, "0");
    const attemptName = `head-a${attemptSuffix}`;
    const name = `gauntlet-${attemptName}-skill-${suffix}`;
    const marker = `fx-gauntlet-${attemptName}-${suffix}`;
    const padding = Array.from(
      { length: descriptionPaddingRows },
      (_, row) => String.fromCharCode("a".charCodeAt(0) + row).repeat(120),
    ).join("");
    const description =
      `${marker} deterministic transcript resize fixture with stable ASCII ` +
      "content alpha 0123456789 beta 0123456789 gamma 0123456789 " +
      "delta 0123456789 epsilon 0123456789 zeta 0123456789" +
      padding;
    return { name, marker, description };
  });
  const creationOrder = attempt % 2 === 0
    ? [...fixtures].reverse()
    : fixtures;
  for (const fixture of creationOrder) {
    const dir = join(skillsRoot, fixture.name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "SKILL.md"),
      [
        "---",
        `name: ${fixture.name}`,
        `description: ${fixture.description}`,
        "---",
        "",
        `# ${fixture.name}`,
        "",
        "Deterministic resize coverage fixture.",
        "",
      ].join("\n"),
    );
  }

  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
    names: fixtures.map(({ name }) => name),
  };
}

function createLargeSkillFixture(attempt: number): LargeSkillFixture {
  return createSkillFixture(attempt, LARGE_SKILL_COUNT, "large-skills");
}

async function waitForTraceText(
  tracePath: string,
  text: string,
  timeoutMs = 30_000,
  pollIntervalMs = 50,
): Promise<string> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    if (trace.includes(text)) return trace;
    await new Promise((resolve) => setTimeout(resolve, pollIntervalMs));
  }
  throw new Error(
    `Timed out waiting for ${JSON.stringify(text)}.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

async function waitForTraceCount(
  tracePath: string,
  text: string,
  minimumCount: number,
  timeoutMs = 30_000,
): Promise<string> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    if (countOccurrences(trace, text) >= minimumCount) return trace;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for ${minimumCount} copies of ${JSON.stringify(text)}.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

async function waitForTapeOutputCount(
  tapePath: string,
  text: string,
  minimumCount: number,
  timeoutMs = 30_000,
): Promise<number> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const output = Buffer.concat(
      (await readWholeStdoutFrames(tapePath, Math.max(0, timeoutMs - (Date.now() - start)))).map((frame) => frame.payload),
    ).toString();
    const count = countOccurrences(output, text);
    if (count >= minimumCount) return count;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(
    `Timed out waiting for ${minimumCount} copies of ${JSON.stringify(text)} in the tape.`,
  );
}

async function waitForQueuedPromptBytes(
  tracePath: string,
  timeoutMs = 30_000,
): Promise<number> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    const matches = [...trace.matchAll(/queued prompt bytes=(\d+)/g)];
    const latest = matches[matches.length - 1];
    if (latest?.[1]) return Number.parseInt(latest[1], 10);
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(
    `Timed out waiting for queued prompt bytes.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

async function waitForSubmittedUserText(
  gateway: ReturnType<typeof startFakeGateway>,
  tracePath: string,
  stderrPath: string,
  timeoutMs = 60_000,
): Promise<string | undefined> {
  const deadline = Date.now() + timeoutMs;
  while (gateway.requests.length === 0 && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  const gatewayRequest = gateway.requests[0];
  if (!gatewayRequest) {
    throw new Error(
      `Gateway request not received.\nTrace:\n${readFileSync(tracePath, "utf8")}\nStderr:\n${
        readFileSync(stderrPath, "utf8")
      }`,
    );
  }

  const request = JSON.parse(gatewayRequest.body) as {
    prompt: Array<{
      role: string;
      content?: Array<{ type: string; text?: string }>;
    }>;
  };
  return [...request.prompt]
    .reverse()
    .find((message) => message.role === "user")
    ?.content?.find((part) => part.type === "text")?.text;
}

async function waitForGatewayRequestCount(
  gateway: ReturnType<typeof startFakeGateway>,
  count: number,
  timeoutMs = 10_000,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (gateway.requests.length < count && Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  expect(gateway.requests.length).toBeGreaterThanOrEqual(count);
}

function committedResizeFrameCount(tracePath: string): number {
  if (!existsSync(tracePath)) return 0;
  return committedTraceAttempts(tracePath).filter((attempt) =>
    attemptHasReason(attempt, "resize")
  ).length;
}

async function waitForCommittedResizeFrame(
  tracePath: string,
  previousCount: number,
  timeoutMs = 10_000,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (committedResizeFrameCount(tracePath) > previousCount) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(
    `Timed out waiting for a committed resize frame.\nTrace:\n${
      existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""
    }`,
  );
}

async function waitForResizeAndInputTapeFrames(
  tapePath: string,
  startFrame: number,
  input: Buffer,
  timeoutMs = 10_000,
): Promise<ReturnType<typeof readTapeFrames>> {
  const deadline = Date.now() + timeoutMs;
  let frames: ReturnType<typeof readTapeFrames> = [];
  while (Date.now() < deadline) {
    frames = (await readWholeTape(tapePath, Math.max(0, deadline - Date.now()))).slice(startFrame);
    const hasResize = frames.some((frame) => frame.kind === 3);
    const hasInput = frames.some((frame) =>
      frame.kind === 2 && frame.payload.includes(input)
    );
    if (hasResize && hasInput) return frames;
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for resize and input tape frames. Recorded kinds: ${
      frames.map((frame) => frame.kind).join(",")
    }`,
  );
}

function setPaneBackground(session: TmuxSession, colour: string): void {
  session.run([
    "set-option",
    "-p",
    "-t",
    session.name,
    "window-style",
    `bg=${colour}`,
  ]);
}

function sendRawTmuxBytes(
  session: TmuxSession,
  bufferSuffix: string,
  bytes: Buffer,
): void {
  const buffer = `${session.name}-${bufferSuffix}`;
  session.run(["load-buffer", "-b", buffer, "-"], {
    input: bytes,
    stdio: ["pipe", "pipe", "pipe"],
  });
  session.run([
    "paste-buffer",
    ...tmuxRawPasteFlags(),
    "-d",
    "-b",
    buffer,
    "-t",
    session.name,
  ]);
}

function startFileApprovalGateway() {
  const gateway = startFakeGateway([
    fakeGatewayToolCall(
      "resize_file_1",
      "write_file",
      {
        path: "resize-approved.txt",
        content: [
          "preview-one",
          "preview-two",
          "preview-three",
          "preview-four",
          "preview-five",
          "preview-six",
          "preview-seven",
          "preview-eight",
          "preview-nine",
          "",
        ].join("\n"),
      },
    ),
    fakeGatewayFinalText("resize denial complete"),
  ]);
  gateways.push(gateway);
  return gateway;
}

function createFileApprovalRoot() {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-resize-file-approval-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission_mode: "ask", permission: {} }),
  );
  tempDirs.push(root);
  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
  };
}

async function waitForMarkersOnDistinctRows(
  s: TmuxSession,
  first: string,
  second: string,
  timeoutMs = 10_000,
): Promise<string[]> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const grid = await s.capturePaneGrid();
    const firstRow = grid.findIndex((line) => line.includes(first));
    const secondRow = grid.findIndex((line) => line.includes(second));
    if (firstRow >= 0 && secondRow >= 0 && firstRow !== secondRow) return grid;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }

  const final = await s.capturePaneGrid();
  throw new Error(
    `Timed out waiting for distinct marker rows: ${first}, ${second}\n${final.join("\n")}`,
  );
}

async function enterHardNewlineInput(
  s: TmuxSession,
  first: string,
  second: string,
): Promise<void> {
  await s.sendLiteral(first);
  await s.sendKeys("-H 1b 0d");
  await s.sendLiteral(second);
  await waitForMarkersOnDistinctRows(s, first, second);
}

async function recoverActiveInput(
  s: TmuxSession,
  markers: string[],
): Promise<void> {
  await s.resizeWindow(80, 24, 500);
  for (const marker of markers) {
    await s.waitForText(marker, 5_000);
  }
  expect(findFooter(await s.capturePaneGrid())).not.toBeNull();
}

function findFooter(grid: string[]): FooterBlock | null {
  return findFooterBlocks(grid).at(-1) ?? null;
}

function findInlineSkillsPicker(
  grid: string[],
): { input: number; topDivider: number; header: number; bottomDivider: number; hint: number } | null {
  const header = grid.findIndex((line) => /^Skills\s/.test(line));
  if (header <= 1 || !isDividerRow(grid[header - 1]!)) return null;
  const input = header - 2;
  if (!isInputRow(grid[input]!)) return null;
  const bottomDivider = grid.findLastIndex((line) => isDividerRow(line));
  if (bottomDivider <= header || bottomDivider + 1 >= grid.length) return null;
  if (!grid[bottomDivider + 1]!.includes("esc close")) return null;
  return {
    input,
    topDivider: header - 1,
    header,
    bottomDivider,
    hint: bottomDivider + 1,
  };
}

function findInlineHelpPicker(
  grid: string[],
): { input: number; topDivider: number; header: number; bottomDivider: number; hint: number } | null {
  const header = grid.findIndex((line) => line.includes("Commands "));
  if (header <= 1 || !isDividerRow(grid[header - 1]!)) return null;
  const input = header - 2;
  if (!isInputRow(grid[input]!)) return null;
  const bottomDivider = grid.findLastIndex((line) => isDividerRow(line));
  if (bottomDivider <= header || bottomDivider + 1 >= grid.length) return null;
  if (!grid[bottomDivider + 1]!.includes("enter open")) return null;
  return {
    input,
    topDivider: header - 1,
    header,
    bottomDivider,
    hint: bottomDivider + 1,
  };
}

async function runLargeSkillResizeAttempt(attempt: number): Promise<string> {
  const fixture = createLargeSkillFixture(attempt);
  const shrinkRows = attempt === 1 ? 24 : 16;
  const tracePath = join(fixture.root, "trace.log");
  const stderrPath = join(fixture.root, "stderr.log");
  const tapePath = join(fixture.root, "session.fxtape");
  const paneBeforeShrinkPath = join(fixture.root, "pane-before-shrink.txt");
  const paneAfterShrinkPath = join(fixture.root, "pane-after-shrink.txt");
  const scrollbackBeforeShrinkPath = join(
    fixture.root,
    "scrollback-before-shrink.txt",
  );
  const scrollbackAfterShrinkPath = join(
    fixture.root,
    "scrollback-after-shrink.txt",
  );
  const panePath = join(fixture.root, "pane-final.txt");
  const scrollbackPath = join(fixture.root, "scrollback-final.txt");
  const statusPath = join(fixture.root, "pane-status.json");
  writeFileSync(stderrPath, "");
  writeFileSync(
    join(fixture.root, "commands.txt"),
    [
      `cwd=${fixture.workspace}`,
      `HOME=${fixture.home}`,
      `binary=${FX_BIN}`,
      "tmux_size=120x34",
      "tmux_remain_on_exit=on",
      `minimum_history_lines=${MINIMUM_RESIZE_HISTORY_LINES}`,
      "1. /skills list",
      `2. resize the window to 70x${shrinkRows}`,
      "3. resize the window to 120x34",
      "4. wait for retained footer-only commit",
      "5. /skills list",
      "",
    ].join("\n"),
  );

  let s: TmuxSession | null = null;
  try {
    s = await createResizeSession({
      cmd: shellQuote(FX_BIN),
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_RECORD: tapePath,
        FX_RECORD_INPUT: "1",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES:
          "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input",
        NO_COLOR: "1",
      },
      width: 120,
      height: 34,
      stderrPath,
      remainOnExit: true,
      minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
    });
    session = s;
    const historyLimit = s.historyLimit();
    expect(historyLimit).toBeGreaterThanOrEqual(MINIMUM_RESIZE_HISTORY_LINES);
    await s.waitForComposer(10_000);

    const menuHeading = "Skills   < All >";
    await s.sendText("/skills list");
    const beforeShrinkGrid = await waitForSkillsMenuGrid(
      s,
      LARGE_SKILL_COUNT,
      30_000,
    );
    expectSkillsMenuGrid(beforeShrinkGrid, LARGE_SKILL_COUNT, fixture.names);
    const beforeShrinkScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(beforeShrinkScrollback);
    writeFileSync(paneBeforeShrinkPath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackBeforeShrinkPath, beforeShrinkScrollback);
    expect(s.paneStatus().dead).toBe(false);

    const beforeShrink = readTraceLines(tracePath).length - 1;
    await s.resizeWindow(70, shrinkRows, 250);
    const shrinkAttempt = await waitForCommittedTraceAttempt(
      tracePath,
      beforeShrink,
      (candidate) => attemptHasReason(candidate, "resize"),
    );
    expect(s.paneSize()).toEqual({ cols: 70, rows: shrinkRows });
    expect(shrinkAttempt.beginLine).toContain("resize");
    const shrinkCycle = await waitForResizeCycle(tracePath, beforeShrink, (cycle) =>
      cycle.oldSize.cols === 120 &&
      cycle.oldSize.rows === 34 &&
      cycle.newSize.cols === 70 &&
      cycle.newSize.rows === shrinkRows
    );
    expect(shrinkCycle.historyRowDelta).toBeGreaterThanOrEqual(0);
    expect(attemptLine(shrinkAttempt, "attempt_result ")).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(shrinkAttempt, "transcript_transition_finalize ")).toContain(
      "body_disposition=paint",
    );
    expect(attemptLine(shrinkAttempt, "[frame_commit] wire_frame ")).toContain("reset=none");
    const shrinkGrid = await waitForSkillsMenuGrid(s, LARGE_SKILL_COUNT);
    expectSkillsMenuGrid(shrinkGrid, LARGE_SKILL_COUNT, fixture.names);
    const shrinkScrollback = await s.captureFullScrollback();
    writeFileSync(paneAfterShrinkPath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackAfterShrinkPath, shrinkScrollback);
    expectNoTranscriptSkillInventory(shrinkScrollback);
    expect(s.paneStatus()).toEqual({ dead: false, status: null });
    expect(s.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");

    const beforeGrow = readTraceLines(tracePath).length - 1;
    await s.resizeWindow(120, 34, 250);
    const growAttempt = await waitForCommittedTraceAttempt(
      tracePath,
      beforeGrow,
      (candidate) => attemptHasReason(candidate, "resize"),
    );
    expect(s.paneSize()).toEqual({ cols: 120, rows: 34 });
    expect(attemptLine(growAttempt, "attempt_result ")).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(growAttempt, "transcript_transition_commit ")).toContain(
      "state=stable",
    );
    const growGrid = await waitForSkillsMenuGrid(s, LARGE_SKILL_COUNT);
    expectSkillsMenuGrid(growGrid, LARGE_SKILL_COUNT, fixture.names);
    const growScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(growScrollback);

    await s.sendKeys("C-[");
    const restoredPane = await s.waitForPane((pane) => {
      const grid = pane.split("\n");
      return (
        pane.includes("𝒇x") &&
        !pane.includes("↑↓ navigate") &&
        findFooter(grid) !== null
      );
    }, 5_000);
    expect(findFooter(restoredPane.split("\n"))).not.toBeNull();
    await s.sendText("/skills list");
    const finalGrid = await waitForSkillsMenuGrid(s, LARGE_SKILL_COUNT);
    expectSkillsMenuGrid(finalGrid, LARGE_SKILL_COUNT, fixture.names);
    const scrollback = await s.captureFullScrollback();
    expect(scrollback).toContain(menuHeading);
    expectNoTranscriptSkillInventory(scrollback);
    const scrollbackLines = scrollback.replace(/\n$/, "").split("\n").length;
    expect(scrollbackLines).toBeLessThan(historyLimit / 2);
    expect(finalGrid.filter(isInputRow)).toHaveLength(1);
    expect(findInlineSkillsPicker(finalGrid)).not.toBeNull();
    expect(s.paneStatus()).toEqual({ dead: false, status: null });
    expect(s.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("InvalidFrameScrollPlan");
    expect(trace).not.toContain("attempt_restore outcome=error");
    expect(existsSync(tapePath)).toBe(true);
    expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);

    writeFileSync(panePath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackPath, scrollback);
    writeFileSync(
      statusPath,
      JSON.stringify(
        {
          pane: s.paneStatus(),
          size: s.paneSize(),
          historyLimit,
          scrollbackLines,
        },
        null,
        2,
      ) + "\n",
    );
    return fixture.root;
  } catch (err) {
    if (s) {
      writeFileSync(panePath, (await s.capturePane()) + "\n");
      writeFileSync(scrollbackPath, await s.captureFullScrollback());
      writeFileSync(
        statusPath,
        JSON.stringify({ pane: s.paneStatus(), size: s.paneSize() }, null, 2) +
          "\n",
      );
    }
    throw err;
  } finally {
    if (s) await s.kill();
    if (session === s) session = null;
  }
}

type RapidSkillAttemptResult = {
  root: string;
  delayMs: number;
  attempt: number;
};

function retainTempDir(path: string): void {
  const index = tempDirs.indexOf(path);
  if (index >= 0) tempDirs.splice(index, 1);
}

async function runRapidSkillResizeAttempt(
  delayMs: number,
  attempt: number,
): Promise<RapidSkillAttemptResult> {
  const fixture = createSkillFixture(
    attempt,
    RAPID_SKILL_COUNT,
    `rapid-${delayMs}ms`,
    3,
  );
  const tracePath = join(fixture.root, "trace.log");
  const stderrPath = join(fixture.root, "stderr.log");
  const tapePath = join(fixture.root, "session.fxtape");
  const panePath = join(fixture.root, "pane-final.txt");
  const scrollbackPath = join(fixture.root, "scrollback-final.txt");
  const classificationPath = join(fixture.root, "classification.json");
  writeFileSync(stderrPath, "");
  writeFileSync(
    join(fixture.root, "commands.txt"),
    [
      `cwd=${fixture.workspace}`,
      `HOME=${fixture.home}`,
      `binary=${FX_BIN}`,
      `inter_resize_delay_ms=${delayMs}`,
      "tmux_size=120x34",
      "1. /skills list",
      "2. resize the window to 70x24",
      `3. wait ${delayMs} ms`,
      "4. resize the window to 120x34",
      "5. /skills list",
      "",
    ].join("\n"),
  );

  let s: TmuxSession | null = null;
  try {
    s = await createResizeSession({
      cmd: shellQuote(FX_BIN),
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_RECORD: tapePath,
        FX_RECORD_INPUT: "1",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES:
          "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input",
        NO_COLOR: "1",
      },
      width: 120,
      height: 34,
      stderrPath,
      remainOnExit: true,
      minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
    });
    session = s;
    await s.waitForComposer(10_000);

    await s.sendText("/skills list");
    const beforeGrid = await waitForSkillsMenuGrid(s, RAPID_SKILL_COUNT);
    expectSkillsMenuGrid(beforeGrid, RAPID_SKILL_COUNT, fixture.names);
    const beforeScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(beforeScrollback);
    writeFileSync(join(fixture.root, "scrollback-before-shrink.txt"), beforeScrollback);

    const beforeShrink = readTraceLines(tracePath).length - 1;
    await s.resizeWindow(70, 24, delayMs);
    writeFileSync(
      join(fixture.root, "scrollback-after-shrink-signal.txt"),
      await s.captureFullScrollback(),
    );
    await s.resizeWindow(120, 34, 250);
    const [shrink, grow] = await waitForResizeCycles(tracePath, beforeShrink);
    expect(s.paneSize()).toEqual({ cols: 120, rows: 34 });

    const growCommit = attemptLine(grow.attempt, "transcript_transition_commit ");
    expect(growCommit).toContain("state=stable");
    const growGrid = await waitForSkillsMenuGrid(s, RAPID_SKILL_COUNT);
    expectSkillsMenuGrid(growGrid, RAPID_SKILL_COUNT, fixture.names);
    const growScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(growScrollback);
    writeFileSync(join(fixture.root, "scrollback-after-grow.txt"), growScrollback);

    expect(attemptLine(shrink.attempt, "transcript_transition_finalize ")).toContain(
      "body_disposition=paint",
    );
    expect(attemptLine(grow.attempt, "transcript_transition_finalize ")).toContain(
      "body_disposition=paint",
    );
    expect(attemptLine(shrink.attempt, "attempt_result ")).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(grow.attempt, "attempt_result ")).toContain(
      "shadow_state=committed",
    );
    expect(attemptLine(shrink.attempt, "[frame_commit] wire_frame ")).toContain(
      "reset=clear",
    );
    expect(attemptLine(grow.attempt, "[frame_commit] wire_frame ")).toContain(
      "reset=clear",
    );

    await s.sendKeys("C-[");
    const dismissed = await s.waitForPane(
      (pane) => {
        const grid = pane.replace(/\n$/, "").split("\n");
        return pane.includes("𝒇x") &&
          !pane.includes("↑↓ navigate") &&
          findFooter(grid) !== null;
      },
      5_000,
    );
    expect(findFooter(dismissed.replace(/\n$/, "").split("\n"))).not.toBeNull();
    await s.sendText("/skills list");
    const finalGrid = await waitForSkillsMenuGrid(s, RAPID_SKILL_COUNT);
    expectSkillsMenuGrid(finalGrid, RAPID_SKILL_COUNT, fixture.names);
    const finalScrollback = await s.captureFullScrollback();
    expectNoTranscriptSkillInventory(finalScrollback);
    expect(finalGrid.filter(isInputRow)).toHaveLength(1);
    expect(findInlineSkillsPicker(finalGrid)).not.toBeNull();
    expect(s.paneStatus()).toEqual({ dead: false, status: null });
    expect(s.isPaneAlive()).toBe(true);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).not.toContain("InvalidFrameScrollPlan");
    expect(trace).not.toContain("attempt_restore outcome=error");

    writeFileSync(panePath, (await s.capturePane()) + "\n");
    writeFileSync(scrollbackPath, finalScrollback);
    writeFileSync(
      classificationPath,
      JSON.stringify(
        {
          delayMs,
          attempt,
          shrink: {
            apply: shrink.applyLine,
            cursor: shrink.cursorLine,
            historyRowDelta: shrink.historyRowDelta,
          },
          grow: {
            apply: grow.applyLine,
            cursor: grow.cursorLine,
            historyRowDelta: grow.historyRowDelta,
            commit: growCommit,
          },
        },
        null,
        2,
      ) + "\n",
    );
    return { root: fixture.root, delayMs, attempt };
  } catch (error) {
    retainTempDir(fixture.root);
    writeFileSync(
      classificationPath,
      JSON.stringify(
        {
          delayMs,
          attempt,
          error: error instanceof Error ? error.message : String(error),
        },
        null,
        2,
      ) + "\n",
    );
    if (s) {
      writeFileSync(panePath, (await s.capturePane()) + "\n");
      writeFileSync(scrollbackPath, await s.captureFullScrollback());
    }
    throw error;
  } finally {
    if (s) await s.kill();
    if (session === s) session = null;
  }
}

describe.skipIf(SKIP)("tui: resize", () => {
  for (const mode of ["choose-tree", "copy-mode"] as const) {
    test(
      `tmux's ${mode} survives settled resize without auto closing`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-resize-${mode}-`)));
        tempDirs.push(root);
        const tracePath = join(root, "trace.log");
        const stderrPath = join(root, "stderr.log");
        writeFileSync(stderrPath, "");
        // Never change the developer's tmux prefix, bindings, or server state.
        const socketName = `fx-resize-${mode}-${process.pid}-${Date.now()}`;
        const onServer = (...args: string[]) =>
          tmux(args, { encoding: "utf8", stdio: "pipe", server: socketName }).trim();
        let client: ReturnType<typeof Bun.spawn> | undefined;
        try {
          // Isolate configuration too: the shared helper expects window index 0.
          onServer("-f", "/dev/null", "new-session", "-d", "-s", "bootstrap", "sleep 120");
          session = await createResizeSession({
            isolated: true,
            socketName,
            width: 120,
            height: 40,
            stderrPath,
            remainOnExit: true,
            env: {
              HOME: join(root, "home"),
              AI_GATEWAY_API_KEY: undefined,
              VERCEL_OIDC_TOKEN: undefined,
              FX_AUTO_UPGRADE: "0",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "frame_schedule,frame_diff,frame_commit,scroll,resize",
              NO_COLOR: "1",
            },
          });
          const active = session;
          onServer("kill-session", "-t", "bootstrap");
          await active.waitForComposer(10_000);
          const pane = onServer("display-message", "-p", "-t", active.name, "#{pane_id}");
          const format = (value: string) =>
            onServer("display-message", "-p", "-t", pane, value);
          const waitForFormat = async (value: string, expected: string) => {
            const deadline = Date.now() + 5_000;
            let actual = "";
            while (Date.now() < deadline) {
              actual = format(value);
              if (actual === expected) return;
              await Bun.sleep(10);
            }
            throw new Error(`tmux format ${value}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
          };
          const waitForSettledResize = (afterLine: number) =>
            waitForCommittedTraceAttempt(
              tracePath,
              afterLine,
              (attempt) => attemptHasReason(attempt, "resize") &&
                attemptLine(attempt, "[frame_commit] wire_frame ")?.includes("reset=clear") === true,
              10_000,
            );
          onServer("set-option", "-g", "prefix", "C-a");
          onServer("bind-key", "-T", "prefix", "s", "choose-tree", "-Zs");
          onServer("bind-key", "-T", "prefix", "[", "copy-mode");
          onServer("set-option", "-g", "status", "off");
          client = Bun.spawn(tmuxArgv(["attach-session", "-t", active.name], socketName), {
            env: { ...process.env, TMUX: undefined, TERM: "xterm-256color" },
            terminal: {
              cols: 120,
              rows: 40,
              data() {}, // Drain client output; pane and trace helpers own assertions.
            },
          });
          await waitForFormat("#{session_attached}", "1");
          const terminal = client.terminal!;

          const beforeSplit = readTraceLines(tracePath).length - 1;
          onServer("split-window", "-v", "-d", "-t", pane, "sleep 120");
          onServer("select-pane", "-t", pane);
          await waitForSettledResize(beforeSplit);
          await active.waitForComposer(10_000);
          expect(format("#{window_zoomed_flag}")).toBe("0");
          const draft = `draft survives ${mode}`;
          terminal.write(draft);
          await active.waitForText(draft, 5_000);

          const beforeMode = readTraceLines(tracePath).length - 1;
          // send-keys bypasses the client's prefix table. These are real PTY
          // keystrokes, so choose-tree -Zs also exercises its implicit zoom.
          terminal.write(mode === "choose-tree" ? "\x01s" : "\x01[");
          const paneMode = mode === "choose-tree" ? "tree-mode" : "copy-mode";
          await waitForFormat("#{pane_mode}", paneMode);
          if (mode === "choose-tree") {
            expect(format("#{window_zoomed_flag}")).toBe("1");
          } else {
            terminal.resize(100, 32);
          }
          const settled = await waitForSettledResize(beforeMode);
          expect(attemptLine(settled, "[frame_commit] wire_frame ")).toContain("reset=clear");
          expect(format("#{pane_mode}")).toBe(paneMode);
          expect(format("#{pane_in_mode}")).toBe("1");
          // Also catch a delayed mode exit after the committed frame.
          await Bun.sleep(250);
          expect(format("#{pane_mode}")).toBe(paneMode);

          // Leave intentionally, then prove neither the prefix nor the quit key
          // leaked into the composer and that ordinary editing still works.
          const beforeExit = readTraceLines(tracePath).length - 1;
          terminal.write("q");
          await waitForFormat("#{pane_in_mode}", "0");
          if (mode === "choose-tree") {
            await waitForFormat("#{window_zoomed_flag}", "0");
            await waitForSettledResize(beforeExit);
          }
          await waitForSettledFooter(active);
          terminal.write(" usable!");
          terminal.write("\x7f");
          const grid = (await active.waitForPane(
            (text) => text.split("\n").some((line) =>
              isInputRow(line) && line.trimEnd().endsWith(`${draft} usable`)
            ),
            5_000,
          )).split("\n");
          expect(findFooter(grid)).not.toBeNull();
          expect(format("#{window_zoomed_flag}")).toBe("0");
          expect(active.isPaneAlive()).toBe(true);
          expect(client.exitCode).toBeNull();
          expectEmptyStderr(stderrPath);
        } finally {
          try {
            if (client) {
              try {
                client.kill("SIGKILL");
                await client.exited;
              } finally {
                client.terminal?.close();
              }
            }
          } finally {
            // afterEach still owns the TmuxSession fixture and temporary files.
            try { onServer("kill-server"); } catch {}
          }
        }
      },
      60_000,
    );
  }

  test(
    "welcome header starts at the first terminal row",
    async () => {
      session = await launchAt(120, 40);

      const grid = await session.capturePaneGrid();
      const headerRow = grid.findIndex((line) => line.includes("𝒇x v"));
      expect(headerRow).toBe(0);
    },
    TIMEOUT,
  );

  test(
    "gated tmux launch retains an immediate nonzero exit without global option changes",
    async () => {
      session = await createResizeSession({ cmd: "sleep 120" });
      const before = globalTmuxOptions();
      let retained: TmuxSession | null = null;
      try {
        retained = await createResizeSession({
          cmd: "/bin/sh -c \"printf 'TMUX_GATED_EXIT_37\\n'; exit 37\"",
          remainOnExit: true,
          minimumHistoryLines: 1,
        });
        expect(paneExitMatches(retained.paneStatus(), 37)).toBe(true);
        expect(await retained.captureFullScrollback()).toContain(
          "TMUX_GATED_EXIT_37",
        );
        expect(globalTmuxOptions()).toEqual(before);
      } finally {
        if (retained) {
          await retained.kill();
          expect(retained.isAlive()).toBe(false);
        }
      }
    },
    TIMEOUT,
  );

  test(
    "gated tmux setup failure cleans the session before releasing the command",
    async () => {
      session = await createResizeSession({ cmd: "sleep 120" });
      const dir = mkdtempSync(join(tmpdir(), "fx-tmux-gate-failure-"));
      tempDirs.push(dir);
      const markerPath = join(dir, "command-ran");
      const before = matchingTestSessions();

      await expect(
        createResizeSession({
          cmd: `printf reached > ${shellQuote(markerPath)}`,
          remainOnExit: true,
          minimumHistoryLines: Number.MAX_SAFE_INTEGER,
        }),
      ).rejects.toThrow("below required minimum");

      expect(matchingTestSessions()).toEqual(before);
      expect(existsSync(markerPath)).toBe(false);
    },
    TIMEOUT,
  );

  test(
    "settled resize replays a long assistant transcript from the header",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-long-transcript-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const markers = Array.from(
        { length: 48 },
        (_, index) => `LONG_RESIZE_REPLAY_MARKER_${String(index).padStart(3, "0")}`,
      );
      const response = markers
        .map(
          (marker) =>
            `${marker} keeps this assistant transcript taller than the terminal viewport.`,
        )
        .join("\n");
      const gateway = startFakeGateway([fakeGatewayFinalText(response)]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: `sh -c ${shellQuote(
          `printf 'PRE_FX_MARKER_long_resize\\n'; exec ${shellQuote(FX_BIN)}`,
        )}`,
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-long-resize-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "frame_schedule,frame_diff,frame_commit,scroll,resize",
          NO_COLOR: "1",
        },
        width: 120,
        height: 34,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the long resize transcript");
      await waitForLiveScrollbackText(session, markers.at(-1)!, 30_000);

      const beforeResize = readTraceLines(tracePath).length - 1;
      await session.resizeWindow(72, 24, 500);
      await waitForCommittedTraceAttempt(
        tracePath,
        beforeResize,
        (candidate) => attemptHasReason(candidate, "resize"),
      );

      const scrollback = await waitForScrollbackWithoutText(
        session,
        "PRE_FX_MARKER_",
      );
      expect(scrollback.match(/𝒇x v\d+\.\d+\.\d+\b/g)).toHaveLength(1);
      expect(scrollback.match(/Run \/help for commands/g)).toHaveLength(1);
      expectOrderedMarkersWithoutBlankHole(scrollback, markers);
      const grid = await waitForSettledFooter(session);
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    LARGE_SKILL_TIMEOUT,
  );

  // The wrap's tests read its bytes, so
  // this one reads what tmux draws. tmux joins a zero-width character to the
  // cell before it, so one that a break leaves alone shows on the gutter, or
  // on a row of only blanks.
  test(
    "a reply's zero-width characters at its breaks show on no gutter and on no row of their own after a resize",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-zero-width-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const response = [
        "abc \u200b def \u0301 ghi",
        "ab \u0301 c",
        "  \u0301def",
        "  \u200b   abcdef",
        "See[^1]",
        "[^1]: \u200b  abc",
        "ZERO_WIDTH_DONE",
      ].join("\n\n");
      const gateway = startFakeGateway([fakeGatewayFinalText(response)]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-zero-width-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "frame_schedule,frame_diff,frame_commit,scroll,resize",
          NO_COLOR: "1",
        },
        width: 80,
        height: 30,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("show the zero-width breaks");
      await waitForLiveScrollbackText(session, "ZERO_WIDTH_DONE", 30_000);

      const mark = /[\u0300-\u036f\u200b-\u200d]/;
      for (const width of [5, 4, 3]) {
        const beforeResize = readTraceLines(tracePath).length - 1;
        await session.resizeWindow(width, 30, 500);
        await waitForCommittedTraceAttempt(
          tracePath,
          beforeResize,
          (candidate) => attemptHasReason(candidate, "resize"),
        );
        const rows = (await session.captureFullScrollback()).split("\n");
        // The gutter is two columns at these widths. A mark on a space of the
        // line's own, after it, marks that space and stays.
        const onGutter = rows.filter((row) => /^ {0,2}[\u0300-\u036f\u200b-\u200d]/.test(row));
        const ofMarks = rows.filter(
          (row) => mark.test(row) && row.replace(/[\s\u0300-\u036f\u200b-\u200d]/g, "") === "",
        );
        expect({ width, onGutter, ofMarks }).toEqual({ width, onGutter: [], ofMarks: [] });
      }
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "a tmux that does not answer holds neither typed text nor the resize and Ctrl+L repaints, which still clear the scrollback",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-resize-slow-tmux-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const bin = join(root, "bin");
      const hold = join(root, "tmux-hold");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(bin);
      writeFileSync(stderrPath, "");
      // The tmux that fx finds first on its PATH answers nothing while the
      // hold file exists, like a tmux server busy with another client. It
      // gives up after 30 seconds, so no copy outlives the test.
      writeFileSync(hold, "");
      writeFileSync(
        join(bin, "tmux"),
        [
          "#!/bin/sh",
          "i=0",
          `while [ -e ${shellQuote(hold)} ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done`,
          "exit 1",
          "",
        ].join("\n"),
        { mode: 0o755 },
      );
      const markers = Array.from(
        { length: 48 },
        (_, index) => `SLOW_TMUX_MARKER_${String(index).padStart(3, "0")}`,
      );
      const response = markers
        .map(
          (marker) =>
            `${marker} keeps this assistant transcript taller than the terminal viewport.`,
        )
        .join("\n");
      const gateway = startFakeGateway([fakeGatewayFinalText(response)]);
      gateways.push(gateway);
      const header = /𝒇x v\d+\.\d+\.\d+\b/g;
      try {
        session = await createResizeSession({
          cmd: `sh -c ${shellQuote(
            `printf 'PRE_FX_MARKER_slow_tmux\\n'; exec ${shellQuote(FX_BIN)}`,
          )}`,
          cwd: workspace,
          env: {
            HOME: home,
            PATH: `${bin}:${process.env.PATH}`,
            AI_GATEWAY_API_KEY: "fake-slow-tmux-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
          },
          width: 120,
          height: 34,
          stderrPath,
          remainOnExit: true,
          minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
        });
        await session.waitForComposer(10_000);
        await session.sendText("render the slow tmux transcript");
        await waitForLiveScrollbackText(session, markers.at(-1)!, 30_000);

        await session.resizeWindow(72, 24);
        const resizeDraft = "typed after the resize";
        await session.sendLiteral(resizeDraft);
        await session.waitForText(resizeDraft, 5_000);
        const resized = await waitForScrollbackWithoutText(session, "PRE_FX_MARKER_");
        expect(resized.match(header)).toHaveLength(1);
        expectOrderedMarkersWithoutBlankHole(resized, markers);
        expect(countOccurrences(resized, resizeDraft)).toBe(1);

        await session.sendKeys("C-l");
        const clearDraft = `${resizeDraft} and the clear`;
        await session.sendLiteral(" and the clear");
        await session.waitForText(clearDraft, 5_000);
        const cleared = await waitForScrollbackWithoutText(session, "SLOW_TMUX_MARKER_");
        expect(cleared.match(header)).toHaveLength(1);
        expect(countOccurrences(cleared, clearDraft)).toBe(1);
        expect(findFooterBlocks(await waitForSettledFooter(session))).toHaveLength(1);
        expect(session.isPaneAlive()).toBe(true);
        expectEmptyStderr(stderrPath);
      } finally {
        rmSync(hold, { force: true });
      }
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "a resize signal at fx's own size repaints a screen the terminal moved, so the footer stays on the last row",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-resize-bounce-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const markers = Array.from(
        { length: 40 },
        (_, index) => `BOUNCE_RESIZE_MARKER_${String(index).padStart(3, "0")}`,
      );
      const gateway = startFakeGateway([
        fakeGatewayFinalText(markers.map((marker) => `${marker} fills the screen above the footer.`).join("\n")),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-bounce-resize-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "resize",
          NO_COLOR: "1",
        },
        width: 100,
        height: 30,
        stderrPath,
        remainOnExit: true,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the bounce transcript");
      await session.waitForReplyAndTurnEnd(markers.at(-1)!, 30_000);
      await session.waitForStableComposer(10_000);
      const idle = await waitForSettledFooter(session);
      const footerRow = idle.at(-1)!;
      expect(footerRow.trim()).not.toBe("");

      // A terminal that goes to fewer rows and back before fx reads its size,
      // as a hidden tab of a terminal built on Ghostty can, leaves the screen
      // moved up: its top rows in history and blank rows at the bottom. Move
      // it the same way here.
      const paneTty = session.run(
        ["display-message", "-p", "-t", session.name, "#{pane_tty}"],
        { encoding: "utf8", stdio: "pipe" },
      ).trim();
      writeFileSync(paneTty, "\x1b[30;1H\n\n");
      await session.waitForPane((text) => {
        const rows = text.replace(/\n$/, "").split("\n");
        return rows.at(-3) === footerRow && rows.at(-1)!.trim() === "";
      }, 10_000);

      // fx reads one size, its own, for the signal.
      const resetsBefore = countOccurrences(
        readTraceLines(tracePath).join("\n"),
        "settled_reset_committed",
      );
      process.kill(session.processPid(), "SIGWINCH");
      await waitForTraceCount(tracePath, "settled_reset_committed", resetsBefore + 1, 10_000);
      const repainted = (await session.waitForPane(
        (text) => text.replace(/\n$/, "").split("\n").at(-1) === footerRow,
        10_000,
      )).replace(/\n$/, "").split("\n");
      expect(findFooterBlocks(repainted)).toHaveLength(1);
      expect(repainted.join("\n")).toContain(markers.at(-1)!);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    60_000,
  );

  test(
    "an MCP server that connects after the first /mcp command shows nowhere, and the footer stays on the last row of a full screen",
    async () => {
      const root = realpathSync(mkdtempSync(join("/tmp", "fx-activity-row-goes-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const markers = Array.from(
        { length: 40 },
        (_, index) => `ACTIVITY_ROW_MARKER_${String(index).padStart(3, "0")}`,
      );
      const gateway = startFakeGateway([
        fakeGatewayFinalText(markers.map((marker) => `${marker} fills the screen above the footer.`).join("\n")),
      ]);
      gateways.push(gateway);
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-activity-row-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        NO_COLOR: "1",
      };
      session = await createResizeSession({ cmd: shellQuote(FX_BIN), cwd: workspace, env, width: 100, height: 30 });
      await session.waitForComposer(10_000);
      await session.sendText("render the activity row transcript");
      await session.waitForReplyAndTurnEnd(markers.at(-1)!, 30_000);
      await session.waitForStableComposer(10_000);
      await session.kill();
      session = null;

      // A server that is slow to start shows nowhere while it connects: a
      // healthy server needs nothing from the person. Before, an activity row
      // above the composer said it, and its removal left the footer two rows
      // up with blank rows under it; then the status line counted it.
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({
          mcpServers: {
            slow: {
              command: process.execPath,
              args: [join(import.meta.dir, "fixtures", "mcp-modern-stdio.mjs")],
              env: { FX_MCP_DISCOVER_DELAY_MS: "3000", FX_MCP_WIRE_LOG: join(root, "wire.jsonl") },
            },
          },
        }),
      );
      const listed = () => existsSync(join(root, "wire.jsonl")) && readFileSync(join(root, "wire.jsonl"), "utf8").includes('"method":"tools/list"');
      session = await createResizeSession({
        cmd: `${shellQuote(FX_BIN)} --continue`,
        cwd: workspace,
        env,
        width: 100,
        height: 30,
        stderrPath,
        remainOnExit: true,
      });
      const lastRow = (text: string) => text.replace(/\n$/, "").split("\n").at(-1)!;
      await session.waitForPane((text) => text.includes(markers.at(-1)!) && lastRow(text).trim() !== "", 15_000);
      // A launch starts no server: the first `/mcp` command starts `slow`.
      await session.sendText("/mcp list");
      // Every screen until `slow` answers and fx asks for its tools: no MCP words, the footer once, on the last row.
      // `sendText` returns before fx processes the queued keys, so early polls may show the empty composer before
      // typing or the open `/mcp list` completion popup (where `findFooterBlocks` expects the closed composer spacer);
      // require the single closed footer once `» mcp:` proves `/mcp list` ran and closed the popup.
      let wrong = "";
      let submitted = false;
      await session.waitForPane((pane) => {
        const rows = pane.replace(/\n$/, "").split("\n");
        if (!submitted && pane.includes("» mcp:") && !pane.includes("/mcp list") && !pane.includes("configured servers")) {
          submitted = true;
        }
        const fine = !/MCP: connecting|Connecting \d+ MCP server/.test(pane) && rows.length === 30 &&
          rows.at(-1)!.trim() !== "" && (!submitted || findFooterBlocks(rows).length === 1) && pane.includes(markers.at(-1)!);
        if (!fine && wrong === "") wrong = pane;
        return listed();
      }, 15_000);
      expect(submitted).toBe(true);
      expect(wrong).toBe("");
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    60_000,
  );

  test(
    "live command resize preserves current grouped scrollback while output is folded",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-live-command-scrollback-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      const preFxMarker = "PRE_FX_RESIZE_STREAM_MARKER";
      const finalResponse = "RESIZE_STREAM_FINAL_RESPONSE";
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );
      writeFileSync(stderrPath, "");

      const command =
        "for i in $(seq 1 96); do printf 'resize-stream-marker %03d\\n' \"$i\"; sleep 0.03; done";
      const gateway = startFakeGateway([
        fakeShellRun("resize-live-command", command, { timeout_ms: 600_000 }),
        fakeGatewayFinalText(finalResponse),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: `sh -c ${shellQuote(
          `printf '${preFxMarker}\\n'; exec ${shellQuote(FX_BIN)}`,
        )}`,
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-resize-command-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "frame_schedule,frame_diff,frame_commit,scroll,resize",
          NO_COLOR: "1",
        },
        width: 110,
        height: 32,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("stream the resize marker command");
      // The loop's row shows its steps in short form, with the `seq` its
      // word list runs.
      await session.waitForText("Running seq, printf, sleep", TIMEOUT);

      const resizeCount = committedResizeFrameCount(tracePath);
      await new Promise((resolve) => setTimeout(resolve, 350));
      await session.resizeWindow(64, 16, 250);
      await waitForCommittedResizeFrame(tracePath, resizeCount);
      await waitForLiveScrollbackText(session, finalResponse, TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback.match(/𝒇x v\d+\.\d+\.\d+\b/g)).toHaveLength(1);
      expect(scrollback.match(/Run \/help for commands/g)).toHaveLength(1);
      expect(scrollback).toContain("stream the resize marker command");
      expect(scrollback).not.toContain(preFxMarker);
      expect(scrollback).toMatch(/^● Ran seq, printf, sleep ✓$/m);
      expect(scrollback).not.toContain("resize-stream-marker 001");
      expect(scrollback).not.toContain("resize-stream-marker 096");
      expect(scrollback).toContain(finalResponse);
      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(tracePath, "utf8")).not.toContain("InvalidFrameScrollPlan");
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      const grid = await waitForSettledFooter(session);
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT,
  );

  test("compact tool rows never shrink when a search succeeds on retry", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-search-retry-")));
    tempDirs.push(root);
    const workspace = join(root, "workspace");
    const folder = join(workspace, "notes");
    const tape = join(root, "search.tape");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(workspace);
    const restore = () => {
      mkdirSync(folder);
      writeFileSync(join(folder, "a.txt"), "needle\n");
    };
    restore();
    const search = (id: string) => fakeGatewayToolCall(id, "grep_files", { pattern: "needle", path: "notes" });
    const retry = Promise.withResolvers<Response>();
    const held = heldFakeGatewayFinalText();
    const gateway = startFakeGateway([
      fakeGatewaySse([
        { type: "text-delta", id: "intro", delta: Array.from({ length: 12 }, (_, i) => `Note ${i}.\n\n`).join("") },
        { type: "tool-call", toolCallId: "first", toolName: "grep_files", input: { pattern: "needle", path: "notes" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      search("second"),
      () => {
        rmSync(folder, { recursive: true });
        return search("missing");
      },
      () => retry.promise,
      () => held.response,
    ]);
    gateways.push(gateway);
    session = await createResizeSession({
      cwd: workspace, width: 92, height: 15, stderrPath,
      env: {
        HOME: join(root, "home"), AI_GATEWAY_API_KEY: "fake-search-retry", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_RECORD: tape,
      },
    });
    await session.waitForComposer();
    await session.sendText("Search the notes again.");
    try {
      await session.waitForText("└ Couldn't search needle", TIMEOUT);
      restore();
      retry.resolve(search("retry"));
      const pane = await session.waitForText("Searched needle ×3", TIMEOUT);
      const lines = pane.split("\n").map(line => line.trim());
      const last = lines.findLastIndex(line => /^[●├└] /.test(line));
      expect(last).toBeGreaterThan(0);
      expect(lines.slice(last + 1).findIndex(Boolean)).toBe(1);
    } finally {
      retry.resolve(fakeGatewayFinalText("STOP"));
      held.release("SEARCH_FINISHED");
    }
    await session.waitForReplyAndTurnEnd("SEARCH_FINISHED", TIMEOUT);
    const frames = execFxSync(["replay", tape, "--frames"], { cwd: workspace, encoding: "utf8" });
    let height = 0;
    for (const frame of frames.split(/^--- frame /m)) {
      const rows = frame.split("\n").filter(line => /^\|[●├└] /.test(line));
      expect(rows.length).toBeGreaterThanOrEqual(height);
      height = rows.length;
    }
    expect(height).toBe(3);
    const history = await session.captureFullScrollback();
    expect(history).toContain("├ Searched needle ×3");
    expect(history).toContain("└ Couldn't search needle");
    await session.resizeWindow(92, 40, 250);
    await session.sendKeys("C-o");
    const expanded = await session.waitForText("esc close", TIMEOUT);
    expect((expanded.match(/Searched needle/g) ?? []).length).toBeGreaterThanOrEqual(3);
    expect(expanded).toContain("Couldn't search needle");
    await session.sendKeys("C-o");
    await session.waitForComposer(TIMEOUT);
    expectEmptyStderr(stderrPath);
  }, TIMEOUT * 3);

  test("a repeated command changes status in place across a file read", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-running-repeat-")));
    tempDirs.push(root);
    const workspace = join(root, "workspace");
    mkdirSync(workspace);
    writeFileSync(join(workspace, "notes.txt"), "sample\n");
    writeFileSync(join(workspace, "check.sh"), [
      "if [ -f first ]; then",
      "  : > running",
      "  while [ ! -f release ]; do sleep 0.05; done",
      "fi",
      ": > first",
    ].join("\n"));
    const held = heldFakeGatewayFinalText();
    const gateway = startFakeGateway([
      fakeShellRun("first", "sh check.sh"),
      fakeGatewayToolCall("read", "read_file", { path: "notes.txt" }),
      fakeShellRun("repeat", "sh check.sh"),
      () => held.response,
    ]);
    gateways.push(gateway);
    const stderrPath = join(root, "stderr.log");
    session = await createResizeSession({
      cwd: workspace, width: 92, height: 24, stderrPath,
      env: {
        HOME: join(root, "home"), AI_GATEWAY_API_KEY: "fake-running-repeat", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
    });
    await session.waitForComposer();
    await session.sendText("Check before and after reading the file.");
    try {
      // Wait for Read notes.txt too so the first single-tool "Running sh check.sh"
      // frame cannot satisfy the predicate after the second command creates `running`.
      const live = await session.waitForPane(
        pane => existsSync(join(workspace, "running")) && pane.includes("Read notes.txt") && pane.includes("Running sh check.sh"),
        TIMEOUT,
      );
      const children = (pane: string) => pane.split("\n").map(line => line.trim()).filter(line => /^[├└] /.test(line));
      expect(children(live)).toEqual(["├ Ran sh check.sh", "├ Read notes.txt", "└ Running sh check.sh"]);
      writeFileSync(join(workspace, "release"), "");
      held.release("REPEAT_FINISHED");
      const done = await session.waitForReplyAndTurnEnd("REPEAT_FINISHED", TIMEOUT);
      expect(children(done)).toEqual(["├ Ran sh check.sh", "├ Read notes.txt", "└ Ran sh check.sh"]);
    } finally {
      writeFileSync(join(workspace, "release"), "");
      held.release("REPEAT_FINISHED");
    }
    expectEmptyStderr(stderrPath);
  }, TIMEOUT * 3);

  test("a tall live tool group keeps each change in native scrollback before the reply", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tall-group-")));
    tempDirs.push(root);
    const workspace = join(root, "workspace");
    mkdirSync(workspace);
    const paths = Array.from({ length: 26 }, (_, i) => `change-${i}.txt`);
    const write = (path: string) => fakeGatewayToolCall(path, "write_file", { path, content: "sample\n" });
    const more = Promise.withResolvers<Response>();
    const held = heldFakeGatewayFinalText();
    const gateway = startFakeGateway([
      ...paths.slice(0, 16).map(write), () => more.promise,
      ...paths.slice(17).map(write), () => held.response,
    ]);
    gateways.push(gateway);
    const stderrPath = join(root, "stderr.log");
    session = await createResizeSession({
      cwd: workspace, width: 44, height: 14, minimumHistoryLines: 500, stderrPath,
      env: {
        HOME: join(root, "home"), AI_GATEWAY_API_KEY: "fake-tall-group", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
    });
    await session.waitForComposer();
    await session.sendText("Update these files.");
    const changes = (scrollback: string) => scrollback.match(/change-\d+\.txt/g) ?? [];
    try {
      await session.waitForText("Wrote change-15.txt", TIMEOUT);
      await session.resizeWindow(92, 19);
      more.resolve(write(paths[16]));
      await session.waitForText("Wrote change-25.txt", TIMEOUT);
    } finally {
      more.resolve(fakeGatewayFinalText("STOP"));
      held.release("CHANGES_FINISHED");
    }
    await session.waitForReplyAndTurnEnd("CHANGES_FINISHED", TIMEOUT);
    const finalScrollback = await session.captureFullScrollback();
    expect(changes(finalScrollback)).toEqual(paths);
    expect(finalScrollback).toMatch(/● Wrote files\n\s*├ Wrote change-0\.txt/);
    expect(finalScrollback.match(/● Wrote files/g) ?? []).toHaveLength(1);
    expectEmptyStderr(stderrPath);
  }, TIMEOUT * 3);

  test("a batch taller than the screen keeps one header and never leaves writing labels in history", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tall-batch-")));
    tempDirs.push(root);
    const workspace = join(root, "workspace");
    mkdirSync(workspace);
    const paths = Array.from({ length: 24 }, (_, i) => `file-${String(i).padStart(2, "0")}.txt`);
    const first = paths.slice(0, 6);
    const batch = createHeldSseStream();
    const held = heldFakeGatewayFinalText();
    const gateway = startFakeGateway([
      ...first.map((path) => fakeGatewayToolCall(path, "write_file", { path, content: "ok\n" })),
      batch.response, () => held.response,
    ]);
    gateways.push(gateway);
    const stderrPath = join(root, "stderr.log");
    session = await createResizeSession({
      cwd: workspace, width: 85, height: 16, minimumHistoryLines: 500, stderrPath,
      env: {
        HOME: join(root, "home"), AI_GATEWAY_API_KEY: "fake-tall-batch", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
    });
    const files = (text: string) => text.match(/file-\d+\.txt/g) ?? [];
    try {
      await session.waitForComposer();
      await session.sendText("Change the files.");
      await session.waitForText(`Wrote ${first.at(-1)}`, TIMEOUT);
      for (const path of paths.slice(first.length)) {
        batch.sendRaw(gatewayStreamedCall({ name: "write_file", id: path, args: { path, content: "ok\n" } }));
        await session.waitForText(`Writing ${path}`, TIMEOUT);
      }
      const preview = await session.captureFullScrollback();
      expect(preview).toContain("└ Writing file-23.txt");
      expect(existsSync(join(workspace, paths[6]))).toBe(false);
      await session.resizeWindow(99, 22);
      batch.sendRaw(sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }) + sseData("[DONE]"));
      batch.close();
      await session.waitForText("Wrote file-23.txt", TIMEOUT);
    } finally {
      batch.close();
      held.release("BATCH_FINISHED");
    }
    await session.waitForReplyAndTurnEnd("BATCH_FINISHED", TIMEOUT);
    const final = await session.captureFullScrollback();
    expect(files(final)).toEqual(paths);
    expect(final.match(/● Wrote files/g) ?? []).toHaveLength(1);
    expect(final).toMatch(/● Wrote files\n\s*├ Wrote file-00\.txt/);
    expect(final).not.toMatch(/\n\n[├└]/);
    expect(final).not.toMatch(/Writing|Preparing|Pending/);
    expectEmptyStderr(stderrPath);
  }, TIMEOUT * 3);

  test("a settled resize while a tall tool batch is executing never commits a live header to scrollback", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-mid-batch-reset-")));
    tempDirs.push(root);
    const workspace = join(root, "workspace");
    mkdirSync(workspace);
    const started = join(root, "gate.started");
    const release = join(root, "gate.release");
    writeFileSync(
      join(workspace, "gate.sh"),
      `: > ${shellQuote(started)}\nwhile [ ! -f ${shellQuote(release)} ]; do sleep 0.02; done\n`,
    );
    const paths = Array.from({ length: 24 }, (_, i) => `file-${String(i).padStart(2, "0")}.txt`);
    const held = heldFakeGatewayFinalText();
    const calls = [
      ...paths.slice(0, 22).map((path) => ({
        type: "tool-call",
        toolCallId: path,
        toolName: "write_file",
        input: JSON.stringify({ path, content: "ok\n" }),
      })),
      {
        type: "tool-call",
        toolCallId: "gate",
        toolName: "shell",
        input: JSON.stringify({ action: "run", command: "sh gate.sh" }),
      },
      ...paths.slice(22).map((path) => ({
        type: "tool-call",
        toolCallId: path,
        toolName: "write_file",
        input: JSON.stringify({ path, content: "ok\n" }),
      })),
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ];
    const gateway = startFakeGateway([() => fakeGatewaySse(calls), () => held.response]);
    gateways.push(gateway);
    const stderrPath = join(root, "stderr.log");
    const tracePath = join(root, "trace.log");
    session = await createResizeSession({
      cwd: workspace, width: 85, height: 16, minimumHistoryLines: 500, stderrPath,
      env: {
        HOME: join(root, "home"), AI_GATEWAY_API_KEY: "fake-mid-batch-reset", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "scroll,resize,tool",
      },
    });
    const files = (text: string) => text.match(/file-\d+\.txt/g) ?? [];
    try {
      await session.waitForComposer();
      await session.sendText("Change the files and run the gate.");
      await waitForCondition(() => existsSync(started), "gate.sh to start executing", TIMEOUT);
      await session.waitForText("Wrote file-21.txt", TIMEOUT);
      await session.resizeWindow(99, 22, 0);
      await waitForTraceCount(tracePath, "settled_reset_committed", 1, TIMEOUT);
      const trace = readFileSync(tracePath, "utf8");
      const resetLine = trace.split("\n").find((line) => line.includes("source_state=reset")) ?? "";
      expect(resetLine, `trace: ${tracePath}`).toContain("finality_hold=true");
      const midHistory = (await session.captureFullScrollback()).split("\n").slice(0, -22).join("\n");
      expect(midHistory, `trace: ${tracePath}`).not.toMatch(/running|Writing|Preparing|preparing|Pending/);
    } finally {
      writeFileSync(release, "go\n");
      held.release("MID_BATCH_DONE");
    }
    await session.waitForReplyAndTurnEnd("MID_BATCH_DONE", TIMEOUT);
    const final = await session.captureFullScrollback();
    expect(files(final), `trace: ${tracePath}`).toEqual(paths);
    expect(final.match(/● Wrote files, ran a command ✓/g) ?? [], `trace: ${tracePath}`).toHaveLength(1);
    expect(final, `trace: ${tracePath}`).toMatch(/● Wrote files, ran a command ✓\n\s*├ Wrote file-00\.txt/);
    expect(final, `trace: ${tracePath}`).not.toMatch(/running|Writing|Preparing|preparing|Pending/);
    expectEmptyStderr(stderrPath);
  }, TIMEOUT * 3);

  test("streamed tool groups enter native scrollback once and in order", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tool-history-")));
    tempDirs.push(root);
    const workspace = join(root, "workspace");
    mkdirSync(workspace);
    const paths = Array.from({ length: 14 }, (_, step) => `example-${step}.txt`);
    for (const path of paths) writeFileSync(join(workspace, path), "sample\n");
    const responses = paths.map((path, step) => {
      const events: object[] = [];
      if (step % 2 === 0) {
        events.push({ type: "text-delta", id: `text-${step}`, delta: `MARK_${step}_ Checking the next group.\n\n` });
      }
      // Stream the calls before their results so fx paints and then revises each group.
      for (const [index, toolName] of ["shell", "read_file", "shell"].entries()) {
        const id = `call-${step}-${index}`;
        const input = toolName === "read_file" ? { path } : {
          request: { action: "run", command: `seq 1 ${20 + step + index}`, profile: "clean" },
        };
        events.push(
          { type: "tool-input-start", id, toolName },
          { type: "tool-input-delta", id, delta: JSON.stringify(input) },
          { type: "tool-input-end", id },
          { type: "tool-call", toolCallId: id, toolName, input },
        );
      }
      return fakeGatewaySse([...events, { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }]);
    });
    const gateway = startFakeGateway([...responses, fakeGatewayFinalText("HISTORY_FINISHED")]);
    gateways.push(gateway);
    const stderrPath = join(root, "stderr.log");
    session = await createResizeSession({
      cwd: workspace, width: 92, height: 19, minimumHistoryLines: 500, stderrPath,
      env: {
        HOME: join(root, "home"), AI_GATEWAY_API_KEY: "fake-tool-history", FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "full-access", FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
    });
    await session.waitForComposer();
    await session.sendText("Check each item.");
    await session.waitForReplyAndTurnEnd("HISTORY_FINISHED", TIMEOUT);
    const full = await session.captureFullScrollback();
    expect(full.match(/example-\d+\.txt/g)).toEqual(paths);
    expect(full.match(/MARK_\d+_/g)).toEqual(paths.flatMap((_, i) => i % 2 === 0 ? [`MARK_${i}_`] : []));
    expectEmptyStderr(stderrPath);
  }, TIMEOUT * 2);

  test(
    "a long assistant stream keeps every row and the collapsed group in order",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-assistant-retention-")));
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ collapse_tool_calls: true }));
      const children = ["collapsed-child-one.txt", "collapsed-child-two.txt", "collapsed-child-three.txt"];
      for (const path of children) writeFileSync(join(workspace, path), "retained tool fixture\n");
      const streams: ReadableStreamDefaultController<Uint8Array>[] = [];
      const encoder = new TextEncoder();
      let requestIndex = 0;
      const gateway = startDynamicFakeGateway(() => {
        if (requestIndex++ === 1) return fakeGatewaySse([
          ...children.map((path, index) => ({
            type: "tool-call", toolCallId: `retention-read-${index}`,
            toolName: "read_file", input: JSON.stringify({ path }),
          })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              streams.push(controller);
              controller.enqueue(encoder.encode(": held response\n\n"));
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      });
      gateways.push(gateway);
      const send = (turn: number, delta: string) => streams[turn].enqueue(
        encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: `answer-${turn}`, delta })}\n\n`),
      );
      const finish = (turn: number) => {
        streams[turn].enqueue(encoder.encode(`data: ${JSON.stringify({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
        })}\n\ndata: [DONE]\n\n`));
        streams[turn].close();
      };
      // Long inert link destinations make each row large without thousands of rows.
      let linkSeed = 0;
      const inertRow = (marker: string) => Array.from({ length: 14 }, (_, index) =>
        `[${index === 0 ? marker : "."}](https://example.invalid/xxxxxxxx${nonRepeatingText(992, linkSeed++ * 10)})`
      ).join("") + "\n\n";
      const old = (id: number) => id === 0
        ? inertRow("RETAIN_OLD_0000")
        : `RETAIN_OLD_${String(id).padStart(4, "0")} immutable sentinel\n\n`;
      const tail = (id: number) => inertRow(`RETAIN_TAIL_${String(id).padStart(4, "0")}`);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN), cwd: workspace, width: 168, height: 75,
        isolated: true, remainOnExit: true, minimumHistoryLines: 10_000, stderrPath,
        env: {
          HOME: home, AI_GATEWAY_API_KEY: "synthetic-retention-key",
          VERCEL_OIDC_TOKEN: undefined, FX_DISABLE_KEYCHAIN: "1",
          FX_E2E_DISABLE_DOTENV: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0",
          FX_TEST_SKIP_ONBOARDING: "1", FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TRACE_SCOPES: "transcript_retention,scroll", FX_TRACE_LOG: tracePath,
          FX_RECORD: join(root, "terminal.fxtape"),
        },
      });
      const waitStream = async (count: number) => {
        const deadline = Date.now() + 15_000;
        while (streams.length < count) {
          expect(Date.now()).toBeLessThan(deadline);
          expect(session!.paneStatus().dead).toBe(false);
          await Bun.sleep(20);
        }
      };
      const expectedRows = (tailCount: number) => [
        ...Array.from({ length: 120 }, (_, id) => `RETAIN_OLD_${String(id).padStart(4, "0")}`),
        ...Array.from({ length: tailCount }, (_, id) => `RETAIN_TAIL_${String(id).padStart(4, "0")}`),
      ];
      const assertRowsFrom = (full: string, tailCount: number) => {
        const ids = [...full.matchAll(/RETAIN_(?:OLD|TAIL)_\d{4}/g)].map(match => match[0]);
        expect(ids).toEqual(expectedRows(tailCount));
        if (tailCount > 0) {
          expect(full.match(/● Read 3 files/g)).toHaveLength(1);
          for (const path of children) expect(full).not.toContain(path);
        }
      };
      const assertRows = async (tailCount: number) => {
        assertRowsFrom(await session!.captureFullScrollback(), tailCount);
      };
      const waitForRows = async (tailCount: number, timeoutMs = 15_000) => {
        const expected = expectedRows(tailCount);
        const full = await session!.waitForStableScrollback((scrollback) => {
          const ids = [...scrollback.matchAll(/RETAIN_(?:OLD|TAIL)_\d{4}/g)].map(match => match[0]);
          return ids.length === expected.length && ids.every((id, index) => id === expected[index]);
        }, timeoutMs, 100);
        assertRowsFrom(full, tailCount);
      };
      await session.waitForStableComposer(15_000);
      await session.sendText("First deterministic response.");
      await waitStream(1);
      send(0, old(0));
      await session.waitForText("RETAIN_OLD_0000", 10_000);
      for (let id = 1; id < 120; id += 4) {
        send(0, Array.from({ length: Math.min(4, 120 - id) }, (_, offset) => old(id + offset)).join(""));
        await Bun.sleep(80);
      }
      finish(0);
      await session.waitForText("RETAIN_OLD_0119", 10_000);
      await session.waitForStableComposer(15_000);
      await assertRows(0);
      await session.sendText("Second deterministic response.");
      await waitStream(2);
      await session.waitForText("● Read 3 files", 10_000);
      send(1, tail(0));
      await session.waitForText("RETAIN_TAIL_0000", 10_000);
      expect(await session.capturePane()).not.toContain("xxxxxxxx");
      for (let id = 1; id < 65; id += 2) {
        send(1, tail(id) + tail(id + 1));
        await Bun.sleep(100);
      }
      await session.waitForText("RETAIN_TAIL_0064", 15_000);
      // Long reply scrollback writes spread across frames; wait for all 65 tail
      // rows to land in order instead of guessing with a fixed sleep.
      await waitForRows(65, 15_000);
      let tailCount = 65;
      for (let id = 65; id < 81; id++) {
        send(1, tail(id));
        await session.waitForText(`RETAIN_TAIL_${String(id).padStart(4, "0")}`, 10_000);
        tailCount = id + 1;
        await waitForRows(tailCount, 10_000);
      }
      finish(1);
      await session.waitForStableComposer(15_000);
      await assertRows(tailCount);
      await session.sendText("/allowlist");
      await session.waitForText("» allowlist: effective", 10_000);
      await session.waitForStableComposer(10_000);
      await assertRows(tailCount);
      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, 10_000);
      expect(session.paneStatus().status).toBe(0);
      expectEmptyStderr(stderrPath);
    },
    120_000,
  );

  for (const { label, large, viewerCols } of [
    { label: "small output", large: false, viewerCols: 0 },
    { label: "large output", large: true, viewerCols: 0 },
    { label: "large output with Ctrl+O", large: true, viewerCols: 80 },
    { label: "large output with Ctrl+O resize 80 to 100", large: true, viewerCols: 100 },
  ]) {
    test(
      `command output keeps native paragraphs in history (${label})`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-command-retention-")));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const tracePath = join(root, "trace.log");
        const stderrPath = join(root, "stderr.log");
        const tapePath = join(root, "terminal.fxtape");
        const releasePath = join(workspace, "release");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace);
        writeFileSync(join(home, ".fx", "settings.json"), "{}");
        writeFileSync(stderrPath, "");
        // Keep geometry and logical rows identical; only the old retained payload differs.
        writeFileSync(join(workspace, "old.txt"), "S".repeat(large ? 1_040_000 : 8_000) + "\n");
        writeFileSync(join(workspace, "new.txt"), "N".repeat(80_000) + "\n");
        writeFileSync(join(workspace, "probe.sh"), [
          "printf started > started",
          "while [ ! -f release ]; do sleep 0.05; done",
          "cat new.txt",
          "printf finished > finished",
          "",
        ].join("\n"));
        const oldLabels = Array.from({ length: 10 }, (_, index) =>
          `RETENTION_OLD_${String(index).padStart(2, "0")}`
        );
        const oldParagraphs = [
          "1. First result remains visible.",
          "Second result retains its own paragraph.",
          "Third result follows one blank separator.",
          "Fourth result ends the first section.",
          "Artifacts: prepared output remains available.",
          "Artifact details retain their original row.",
          "Checks: command output finished successfully.",
          "Check details remain separate from artifacts.",
          "Summary: all earlier results are preserved.",
          "Summary details close the old response.",
        ].map((text, index) => `${oldLabels[index]} ${text}`);
        const laterLabels = Array.from({ length: 24 }, (_, index) =>
          `RETENTION_LATER_${String(index).padStart(2, "0")}`
        );
        const oldResponse = oldParagraphs.join("\n\n");
        const laterResponse = laterLabels.join("\n\n") + "\n\nRETENTION_FINISHED";
        let requestCount = 0;
        const gateway = startDynamicFakeGateway((body) => {
          requestCount++;
          writeFileSync(join(root, `request-${requestCount}.json`), body);
          if (requestCount === 1 || requestCount === 3) return fakeGatewaySse([
            {
              type: "tool-call", toolCallId: `retention-${requestCount}`, toolName: "shell",
              input: { request: {
                action: "run", command: requestCount === 1 ? "cat old.txt" : "sh probe.sh",
                profile: "clean", yield_time_ms: 30_000,
              } },
            },
            ...(requestCount === 3 ? [{
              type: "tool-call", toolCallId: "retention-second-admission", toolName: "shell",
              input: { request: {
                action: "run", command: "printf finished > sibling-finished; printf 'small sibling output\\n'",
                profile: "clean", yield_time_ms: 30_000,
              } },
            }] : []),
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
          return fakeGatewayFinalText(requestCount === 2 ? oldResponse : laterResponse);
        });
        gateways.push(gateway);
        const env = {
          PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home,
          AI_GATEWAY_API_KEY: "synthetic-command-retention", VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
          FX_MODEL: FAKE_GATEWAY_MODEL, FX_MAX_AGENT_STEPS: "4",
          FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_TEST_SKIP_ONBOARDING: "1",
          FX_PERMISSION_MODE: "full-access",
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TRACE_SCOPES: "transcript_retention,command_output,scroll,frame_plan,frame_commit,tool,ui_activity" +
            (viewerCols ? ",full_transcript,full_transcript_cache,resize" : ""),
          FX_TRACE_LOG: tracePath, FX_RECORD: tapePath, FX_RECORD_INPUT: "1",
        };
        const failures: Error[] = [];
        const checks: Record<string, string> = {};
        const check = (name: string, assertion: () => void) => {
          try {
            assertion();
            checks[name] = "PASS";
          } catch (error) {
            checks[name] = String(error);
            failures.push(new Error(`${name}: ${String(error)}`));
          }
        };
        const capture = async (name: string) => {
          const full = await session!.captureFullScrollback();
          writeFileSync(join(root, `${name}.full.txt`), full);
          writeFileSync(join(root, `${name}.ansi`), await session!.captureFullScrollbackEscapes());
          return full;
        };
        const expectHistory = (full: string, later: boolean) => {
          const labels = later ? [...oldLabels, ...laterLabels] : oldLabels;
          const found = [...full.matchAll(/RETENTION_(?:OLD|LATER)_\d{2}/g)].map(match => match[0]);
          expect(found).toEqual(labels);
          for (const label of labels) expect(countOccurrences(full, label)).toBe(1);
          const lines = full.split("\n").map(line => line.trim());
          for (const line of lines) {
            expect((line.match(/RETENTION_(?:OLD|LATER)_\d{2}/g) ?? []).length).toBeLessThanOrEqual(1);
          }
          const paragraphs = later ? [...oldParagraphs, ...laterLabels] : oldParagraphs;
          for (let index = 0; index < labels.length; index++) {
            expect(lines.filter(line => line.includes(labels[index]!))).toEqual([paragraphs[index]!]);
          }
          // Trim cell padding, never newlines: missing or added spacers must fail too.
          const normalized = lines.join("\n");
          for (let index = 1; index < oldParagraphs.length; index++) {
            expect(normalized).toContain(`${oldParagraphs[index - 1]}\n\n${oldParagraphs[index]}`);
          }
          if (later) expect(normalized).toContain(laterResponse);
        };
        let passed = false;
        try {
          session = await createResizeSession({
            cmd: shellQuote(FX_BIN), cwd: workspace, env,
            isolated: true, remainOnExit: true, width: 80, height: 32,
            minimumHistoryLines: 20_000, stderrPath,
          });
          await session.waitForStableComposer(15_000);
          await session.sendText("Produce the old command output and labeled response.");
          await session.waitForReplyAndTurnEnd(oldLabels.at(-1)!, TIMEOUT);
          await session.waitForStableComposer(15_000);
          const seeded = await capture("seeded");
          check("seeded history", () => expectHistory(seeded, false));

          await session.sendText("Run the new prepared output, then the later response.");
          const deadline = Date.now() + 15_000;
          while (!existsSync(join(workspace, "started"))) {
            expect(session.paneStatus().dead).toBe(false);
            expect(Date.now()).toBeLessThan(deadline);
            await Bun.sleep(25);
          }
          await capture("before-output");
          const fullFooter = "esc close · pgup/pgdn scroll";
          if (viewerCols) {
            await session.sendHexBytes(["0f"]);
            await session.waitForText(fullFooter, TIMEOUT);
            await capture("viewer-open-before-output");
            check("viewer opened before the output", () => {
              expect(existsSync(releasePath)).toBe(false);
              expect(existsSync(join(workspace, "finished"))).toBe(false);
              expect(requestCount).toBe(3);
            });
          }
          const traceOffset = readFileSync(tracePath, "utf8").length;
          writeFileSync(releasePath, "go");
          if (viewerCols) {
            const eventsPath = join(sessionDir(home, onlySessionId(home)), "log.jsonl");
            // The main composer and text tail are hidden. Wait for the actual saved
            // assistant and its following completion record, not a viewer repaint.
            await session.waitForPane((pane) => {
              expect(session!.paneStatus().dead).toBe(false);
              expect(pane).toContain(fullFooter);
              const text = readFileSync(eventsPath, "utf8");
              // A concurrent append may end mid-record; parseCompleteJsonlLines skips it.
              const records = parseCompleteJsonlLines<any>(text);
              const assistantIndex = records.findIndex(record =>
                record.kind === "item" && record.type === "assistant" && record.data?.text === laterResponse
              );
              const completed = assistantIndex >= 0 && records.slice(assistantIndex + 1)
                .some(record => record.kind === "turn_committed");
              return completed && requestCount === 4 &&
                existsSync(join(workspace, "finished")) &&
                existsSync(join(workspace, "sibling-finished"));
            }, TIMEOUT);
            checks["viewer turn completed before close"] = "PASS";
            writeFileSync(join(root, "viewer-completed.events.jsonl"), readFileSync(eventsPath));
            const viewerTrace = readFileSync(tracePath, "utf8").slice(traceOffset);
            writeFileSync(join(root, "viewer-completed.trace.log"), viewerTrace);
            await capture("viewer-completed-before-close");
            check("turn completed while viewer owns screen", () => {
              expect(readFileSync(join(workspace, "finished"), "utf8")).toBe("finished");
              expect(readFileSync(join(workspace, "sibling-finished"), "utf8")).toBe("finished");
              expect(gateway.requests).toHaveLength(4);
            });
            if (viewerCols !== 80) {
              const resizeOffset = readFileSync(tracePath, "utf8").length;
              await session.resizeWindow(viewerCols, 32, 0);
              await session.waitForPane((pane) => {
                expect(session!.paneStatus().dead).toBe(false);
                return pane.includes(fullFooter) && readFileSync(tracePath, "utf8")
                  .slice(resizeOffset).includes(`[full_transcript_cache] window cols=${viewerCols} `);
              }, TIMEOUT);
              expect(session.paneSize()).toEqual({ cols: viewerCols, rows: 32 });
              await capture("viewer-resized-before-close");
            }
            expect(await session.capturePane()).toContain(fullFooter);
            await session.sendKeys("Escape");
            await session.waitForPane(pane => !pane.includes(fullFooter) && hasEmptyComposer(pane), TIMEOUT);
            expect(session.paneSize()).toEqual({ cols: viewerCols, rows: 32 });
          }
          await session.waitForText("RETENTION_FINISHED", TIMEOUT);
          await session.waitForStableComposer(15_000);
          const afterOutput = await capture("after-output");
          const boundary = readFileSync(tracePath, "utf8").slice(traceOffset);
          writeFileSync(join(root, "output-trace.log"), boundary);
          check("commands finished", () => {
            expect(readFileSync(join(workspace, "finished"), "utf8")).toBe("finished");
            expect(readFileSync(join(workspace, "sibling-finished"), "utf8")).toBe("finished");
            expect(requestCount).toBe(4);
            expect(gateway.requests).toHaveLength(4);
          });
          check("native history after output", () => expectHistory(afterOutput, true));
          await session.sendText("/allowlist");
          await session.waitForText("» allowlist: effective", 10_000);
          await session.waitForStableComposer(10_000);
          const afterNotice = await capture("after-notice");
          check("native history after a local notice", () => expectHistory(afterNotice, true));
          await session.sendText("/quit");
          await session.waitForPane(() => session!.paneStatus().dead, 10_000);
          check("clean exit", () => {
            expect(session!.paneStatus()).toEqual({ dead: true, status: 0 });
            expectEmptyStderr(stderrPath);
          });
          check("persisted assistant paragraphs", () => {
            const responses = logLines(home, onlySessionId(home))
              .filter((line: any) => line.kind === "item" && line.type === "assistant")
              .map((line: any) => line.data.text);
            expect(responses).toEqual([oldResponse, laterResponse]);
          });
          check("recording replay", () => {
            const replay = bunSpawnFxSync(["replay", tapePath, "--json"], {
              cwd: workspace, env: { ...env, FX_RECORD: undefined, FX_TRACE_LOG: undefined },
            });
            writeFileSync(join(root, "replay.json"), replay.stdout);
            writeFileSync(join(root, "replay.stderr"), replay.stderr);
            expect(replay.exitCode).toBe(0);
            expect(replay.stderr.toString()).toBe("");
            const summary = JSON.parse(replay.stdout.toString());
            expect(summary.frame_count).toBeGreaterThan(0);
            expect(summary.stdout_bytes).toBeGreaterThan(0);
            if (viewerCols) expect(summary.resize_count).toBe(viewerCols === 80 ? 0 : 1);
          });
          if (failures.length) throw new AggregateError(failures, "Command retention checks failed");
          passed = true;
        } finally {
          writeFileSync(releasePath, "cleanup");
          if (session) await capture("last");
          writeFileSync(join(root, "checks.json"), JSON.stringify({ large, viewerCols, requestCount, checks }, null, 2));
          if (passed && !KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
          else console.error(`command retention evidence retained: ${root}`);
        }
      },
      120_000,
    );
  }

  test(
    "structured retention keeps native scrollback complete before resize",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-retention-native-scrollback-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );
      writeFileSync(stderrPath, "");

      const begin = "RETENTION_SCROLLBACK_BEGIN";
      const end = "RETENTION_SCROLLBACK_END";
      const beforeMarkers = Array.from(
        { length: 120 },
        (_, index) => `RETENTION_A_${String(index).padStart(3, "0")}`,
      );
      const afterMarkers = Array.from(
        { length: 120 },
        (_, index) => `RETENTION_B_${String(index).padStart(3, "0")}`,
      );
      const markers = [
        begin,
        ...beforeMarkers,
        ...afterMarkers,
        end,
      ];
      const response = fakeGatewaySse([
        {
          type: "text-delta",
          id: "retention-text-a",
          delta: `${begin}\n${beforeMarkers.map((marker) =>
            `${marker} retained before semantic code block`
          ).join("\n")}\n`,
        },
        {
          type: "text-delta",
          id: "retention-code",
          delta: "```zig\nconst retained_scrollback = true;\n```\n",
        },
        {
          type: "text-delta",
          id: "retention-text-b",
          delta: `${afterMarkers.map((marker) =>
            `${marker} retained after semantic code block`
          ).join("\n")}\n`,
        },
        {
          type: "text-delta",
          id: "retention-tail",
          delta:
            "| phase | state |\n| --- | --- |\n| middle | retained |\n\n---\n" +
            `${end}\n`,
        },
        {
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: {
            inputTokens: { total: 3 },
            outputTokens: { total: 5_000 },
          },
        },
      ]);
      const command =
        `awk 'BEGIN { for (i = 0; i < 13500; i++) printf "RETENTION_SEED_%05d alpha beta gamma delta epsilon zeta eta theta iota kappa lambda\\n", i }'`;
      const gateway = startFakeGateway([
        fakeShellRun("retention-seed", command, { timeout_ms: 600_000 }),
        response,
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-retention-scrollback-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_MAX_AGENT_STEPS: "4",
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
        stderrPath,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("exercise structured retention scrollback");
      await waitForLiveScrollbackText(session, end, 60_000);
      await waitForGatewayRequestCount(gateway, 2, 60_000);
      await session.waitForPane(
        (pane) => pane.includes(end) && hasEmptyComposer(pane),
        60_000,
      );

      const assertMarkersExactlyOnce = (scrollback: string) => {
        for (const marker of markers) {
          expect(countOccurrences(scrollback, marker)).toBe(1);
        }
      };
      const beforeResize = await session.waitForStableScrollback(
        (text) => text.includes(begin) && text.includes(end),
      );
      assertMarkersExactlyOnce(beforeResize);

      await session.resizeWindow(72, 24, 700);
      await waitForSettledFooter(session);
      assertMarkersExactlyOnce(await session.captureFullScrollback());

      await session.resizeWindow(120, 40, 700);
      const grid = await waitForSettledFooter(session);
      assertMarkersExactlyOnce(await session.captureFullScrollback());
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(gateway.requests).toHaveLength(2);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "cancelling a resized command approval keeps one startup banner",
    async () => {
      const testDeadline = Date.now() + TIMEOUT - TEST_TEARDOWN_HEADROOM_MS;
      const remainingTimeout = () => Math.max(0, testDeadline - Date.now());
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-cancel-command-approval-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      const markerPath = join(workspace, "approval-cancel-ran.txt");
      const command = "touch approval-cancel-ran.txt";
      const seedMarker = "APPROVAL_CANCEL_RESIZE_SCROLLBACK_SEED";
      const approvalQuestion = "Would you like to run the following command?";
      const stableCommitTrace = "transcript_transition_commit state=stable";
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "ask", permission: {} }),
      );
      writeFileSync(stderrPath, "");
      writeFileSync(
        join(root, "commands.txt"),
        [
          `binary=${FX_BIN}`,
          "tmux_size=120x36",
          "1. submit seed prompt",
          "2. submit effectful command prompt",
          "3. capture full scrollback",
          "4. resize the window to 88x24",
          "5. capture full scrollback",
          "6. press Escape",
          "7. capture full scrollback",
          "",
        ].join("\n"),
      );

      const gateway = startFakeGateway([
        fakeGatewayFinalText(seedMarker),
        fakeShellRun("approval-cancel-resize", command, { timeout_ms: 600_000 }),
      ]);
      gateways.push(gateway);
      const active = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-approval-cancel-resize-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES:
            "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input,permission,interrupt,render",
          NO_COLOR: "1",
        },
        width: 120,
        height: 36,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      session = active;
      const captureScrollback = async (label: string) => {
        const scrollback = await active.captureFullScrollback();
        writeFileSync(join(root, `${label}-full-scrollback.txt`), scrollback);
        return scrollback;
      };

      await active.waitForComposer(remainingTimeout());
      await active.sendText("Seed the approval cancellation scrollback.");
      await waitForLiveScrollbackText(active, seedMarker, remainingTimeout());
      await waitForGatewayRequestCount(gateway, 1, remainingTimeout());
      await active.waitForPane((pane) => {
        const lastLine = pane.trimEnd().split("\n").at(-1)?.trim() ?? "";
        return pane.includes(seedMarker) && hasEmptyComposer(pane) &&
          lastLine.startsWith("ask ·");
      }, remainingTimeout());

      await active.sendText(`Run command: ${command}`);
      await active.waitForText(approvalQuestion, remainingTimeout());
      await waitForGatewayRequestCount(gateway, 2, remainingTimeout());
      const beforeResizeScrollback = await captureScrollback("before-resize");

      const beforeResizeLine = readTraceLines(tracePath).length - 1;
      await active.resizeWindow(88, 24, 500);
      const resizeAttempt = await waitForCommittedTraceAttempt(
        tracePath,
        beforeResizeLine,
        (candidate) => {
          if (!attemptHasReason(candidate, "resize")) return false;
          const commit = attemptLine(candidate, stableCommitTrace);
          return commit !== undefined &&
            numericTraceField(commit, "history_visual_offset") > 0;
        },
        remainingTimeout(),
      );
      const resizeCommit = attemptLine(resizeAttempt, stableCommitTrace)!;
      expect(numericTraceField(resizeCommit, "history_visual_offset"))
        .toBeGreaterThan(0);
      await active.waitForText(approvalQuestion, remainingTimeout());
      const resizedScrollback = await captureScrollback("resized-approval");

      const beforeCancelLine = readTraceLines(tracePath).length - 1;
      await active.sendKeys("Escape");
      await active.waitForText("▪ Cancelled", remainingTimeout());
      const cancellationAttempt = await waitForCommittedTraceAttempt(
        tracePath,
        beforeCancelLine,
        (candidate) =>
          attemptLine(candidate, stableCommitTrace) !== undefined,
        remainingTimeout(),
      );
      const cleanupAttempt = await waitForCommittedTraceAttempt(
        tracePath,
        cancellationAttempt.endIndex,
        (candidate) =>
          attemptLine(candidate, stableCommitTrace) !== undefined,
        remainingTimeout(),
      );
      const cleanupTrace = readTraceLines(tracePath)
        .slice(cancellationAttempt.endIndex + 1, cleanupAttempt.beginIndex)
        .join("\n");
      expect(cleanupTrace).toMatch(
        /transcript_source_publication_rebased .*reason=lifecycle_pin_cleanup/,
      );
      expect(cleanupTrace).toMatch(
        /transcript_retention_rebase state=stable history=(\d+)->\1 view=(\d+)->\2(?:\s|$)/,
      );
      await active.waitForPane((pane) => {
        const lastLine = pane.trimEnd().split("\n").at(-1)?.trim() ?? "";
        return pane.includes("▪ Cancelled") && lastLine.startsWith("ask ·");
      }, remainingTimeout());
      const afterCancelScrollback = await captureScrollback("after-cancel");

      const transcriptCopyCounts = (scrollback: string) => ({
        startup: scrollback.match(/𝒇x v\d+\.\d+\.\d+\b/g)?.length ?? 0,
        help: countOccurrences(scrollback, "Run /help for commands"),
        recording: countOccurrences(
          scrollback,
          "! recording: visual terminal capture:",
        ),
        seed: countOccurrences(scrollback, seedMarker),
      });
      const counts = {
        beforeResize: transcriptCopyCounts(beforeResizeScrollback),
        resized: transcriptCopyCounts(resizedScrollback),
        afterCancel: transcriptCopyCounts(afterCancelScrollback),
      };
      writeFileSync(
        join(root, "scrollback-counts.json"),
        JSON.stringify(counts, null, 2) + "\n",
      );

      expect(existsSync(markerPath)).toBe(false);
      expect(afterCancelScrollback).toContain("▪ Cancelled");
      expect(afterCancelScrollback).not.toContain(approvalQuestion);
      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const replay = JSON.parse(
        execFxSync(["replay", tapePath, "--json"], { encoding: "utf8" }),
      ) as { resize_count: number };
      expect(replay.resize_count).toBe(1);
      expect(active.paneStatus()).toEqual({ dead: false, status: null });
      expect(active.isPaneAlive()).toBe(true);
      expect(counts.beforeResize).toEqual({
        startup: 1,
        help: 1,
        recording: 1,
        seed: 1,
      });
      expect(counts.resized).toEqual(counts.beforeResize);
      expect(counts.afterCancel).toEqual(counts.beforeResize);
    },
    TIMEOUT,
  );

  test(
    "semantic thematic rule reflows across a live tmux shrink and grow",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-thematic-rule-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const before = "THEMATIC_RULE_BEFORE";
      const after = "THEMATIC_RULE_AFTER";
      const gateway = startFakeGateway([
        fakeGatewayFinalText(`${before}\n\n---\n${after}`),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-thematic-rule-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
        stderrPath,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the thematic rule fixture");
      await waitForLiveScrollbackText(session, after);

      const expectRule = async (cols: number) => {
        const deadline = Date.now() + 10_000;
        const gutter = cols >= 3 ? 2 : cols === 2 ? 1 : 0;
        let grid: string[] = [];
        let terminalRows: string[] = [];
        while (Date.now() < deadline) {
          grid = await session!.capturePaneGrid();
          terminalRows = (await session!.captureFullScrollback()).split("\n");
          const ruleRows = terminalRows.filter((line) => {
            const rule = line.trimEnd();
            return rule.startsWith(" ".repeat(gutter)) &&
              Array.from(rule).filter((glyph) => glyph === "─").length === cols - gutter;
          });
          if (findFooter(grid) !== null && ruleRows.length === 1) break;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }

        const footer = findFooter(grid);
        expect(footer).not.toBeNull();
        const ruleRows = terminalRows.filter((line) => {
          const rule = line.trimEnd();
          return rule.startsWith(" ".repeat(gutter)) &&
            Array.from(rule).filter((glyph) => glyph === "─").length === cols - gutter;
        });
        expect(ruleRows).toHaveLength(1);
        const rule = ruleRows[0]!.trimEnd();
        expect(rule.slice(0, gutter)).toBe(" ".repeat(gutter));
        expect(Array.from(rule).filter((glyph) => glyph === "─")).toHaveLength(
          cols - gutter,
        );
        expect(grid[footer!.input]).toBe("┃");
      };

      await expectRule(120);
      await session.resizeWindow(48, 40, 500);
      await expectRule(48);
      await session.resizeWindow(120, 40, 500);
      await expectRule(120);

      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "list paragraph indentation survives streaming and resize from 167 to 72 columns",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-list-paragraph-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const paragraph =
        "I recommend checking the dev channel every 60 seconds rather than the current 30 minutes. Leave stable-channel behavior unchanged. This detects published releases periodically, not instantly on a main merge.";
      const source = [
        "Recommended fix",
        "",
        "9. Continue polling while ready.",
        `   ${paragraph}`,
        "",
        `10. ${paragraph}`,
        "",
        "- Bullet heading.",
        `  ${paragraph}`,
        "",
        `- ${paragraph}`,
        "",
        "WRAP_REPRO_END",
        "",
      ].join("\n");
      // Split both paragraph prefixes across deltas, including a spaces-only delta.
      const chunks = [
        "Recommended fix\n\n9. Continue polling while ready.\n ",
        "  ",
        paragraph.slice(0, 83),
        `${paragraph.slice(83)}\n\n10. ${paragraph}\n\n- Bullet heading.\n `,
        ` ${paragraph.slice(0, 83)}`,
        `${paragraph.slice(83)}\n\n- ${paragraph}\n\nWRAP_REPRO_END\n`,
      ];
      expect(chunks.join("")).toBe(source);
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-start", id: "list-paragraph" },
          ...chunks.map((delta) => ({ type: "text-delta", id: "list-paragraph", delta })),
          { type: "text-end", id: "list-paragraph" },
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "stop" },
            usage: { inputTokens: { total: 1 }, outputTokens: { total: 200 } },
          },
        ]),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-list-paragraph-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_RECORD: tapePath,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "resize,frame_schedule,scroll",
          NO_COLOR: "1",
        },
        width: 167,
        height: 40,
        stderrPath,
        isolated: true,
        remainOnExit: true,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      const active = session;
      await active.waitForComposer(10_000);
      await active.sendText("render the list wrapping fixture");

      const expectListParagraphs = async (cols: number) => {
        await active.waitForStableScrollback((text) => text.includes("WRAP_REPRO_END"));
        await active.waitForStableComposer();
        const scrollback = (await active.captureFullScrollbackEscapes())
          .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "");
        const lines = scrollback.split("\n");
        const markers = [
          "Recommended fix",
          "9. Continue polling while ready.",
          "10. I recommend checking",
          "• Bullet heading.",
          "• I recommend checking",
          "WRAP_REPRO_END",
        ];
        const rows = semanticMarkerRows(scrollback, markers);
        for (let index = 1; index < rows.length; index++) {
          expect(rows[index]!).toBeGreaterThan(rows[index - 1]!);
        }
        const normalize = (text: string) => text.trim().replace(/\s+/g, " ");
        expect(normalize(lines.slice(rows[0], rows[5]! + 1).join("\n")))
          .toBe(normalize(source.replace(/^- /gm, "• ")));
        expect(countOccurrences(scrollback, "I recommend checking")).toBe(4);

        // Ordered numbers are right-aligned, so the markers of items 9 and
        // 10 end in the same column and their text starts two columns later.
        expect(lines[rows[1]!]!.indexOf("9. Continue")).toBe(4);
        expect(lines[rows[2]!]!.indexOf("10. I recommend")).toBe(3);
        for (const [start, end, firstIndent, indent, marker] of [
          [rows[1]! + 1, rows[2]!, 7, 7, ""],
          [rows[2]!, rows[3]!, 3, 7, "10. "],
          [rows[3]! + 1, rows[4]!, 4, 4, ""],
          [rows[4]!, rows[5]!, 2, 4, "• "],
        ] as const) {
          const paragraphRows = lines.slice(start, end).filter((line) => line.trim() !== "");
          expect(paragraphRows.length).toBeGreaterThan(1);
          for (const [index, line] of paragraphRows.entries()) {
            const expectedIndent = index === 0 ? firstIndent : indent;
            expect(line.length - line.trimStart().length).toBe(expectedIndent);
            expect(line.length).toBeLessThanOrEqual(cols);
          }
          const text = paragraphRows.map((line) => line.trim());
          expect(text[0]!.startsWith(marker)).toBe(true);
          text[0] = text[0]!.slice(marker.length);
          expect(text.join(" ")).toBe(paragraph);
        }
        const grid = await active.capturePaneGrid();
        expect(grid.filter((line) => line.trim() === "┃")).toHaveLength(1);
        expect(findFooter(grid)).not.toBeNull();
        expect(active.paneStatus()).toEqual({ dead: false, status: null });
        expectEmptyStderr(stderrPath);
      };

      await expectListParagraphs(167);
      await active.resizeWindow(72, 40, 500);
      await waitForTraceCount(tracePath, "settled_reset_committed", 1);
      await expectListParagraphs(72);
      await active.sendLiteralText("composer remains usable");
      await active.waitForText("┃ composer remains usable");
      await active.sendKeys("C-u");
      await active.waitForStableComposer();
      expect(gateway.requests).toHaveLength(1);
      await active.sendText("/quit");
      const exitDeadline = Date.now() + TIMEOUT;
      while (!active.paneStatus().dead && Date.now() < exitDeadline) {
        await Bun.sleep(25);
      }
      expect(active.paneStatus()).toEqual({ dead: true, status: 0 });
      expectEmptyStderr(stderrPath);

      const replay = bunSpawnFxSync(["replay", tapePath, "--json"], {
        cwd: workspace,
        env: fxChildEnv({ HOME: home, FX_SOUND: "0", FX_AUTO_UPGRADE: "0" }),
      });
      expect(replay.exitCode).toBe(0);
      expect(replay.stderr.toString()).toBe("");
      expect(JSON.parse(replay.stdout.toString()).resize_count).toBe(1);
    },
    60_000,
  );

  test(
    "nested Markdown blockquote reflows across a live tmux shrink and grow",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-nested-blockquote-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const sentinel = "NESTED_QUOTE_RESIZE_SENTINEL";
      const lazySentinel = "LAZY_NESTED_QUOTE_RESIZE_SENTINEL";
      const gateway = startFakeGateway([
        fakeGatewayFinalText(
          `> > ${sentinel} keeps the full nested quote prefix visible while this deliberately long assistant response wraps across multiple terminal rows during the live resize exercise.\n${lazySentinel} keeps both quote rules without repeating the source markers while this continuation also wraps during the live resize exercise.`,
        ),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-nested-blockquote-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "resize,frame_schedule,scroll",
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
        stderrPath,
      });
      await session.waitForComposer(10_000);
      await session.sendText("render the nested blockquote fixture");
      await waitForLiveScrollbackText(session, lazySentinel);

      const expectNestedQuote = async (cols: number, minimumRows: number) => {
        const deadline = Date.now() + 10_000;
        const gutter = cols >= 3 ? 2 : cols === 2 ? 1 : 0;
        const prefix = " ".repeat(gutter) + "│ │ ";
        let grid: string[] = [];
        let terminalRows: string[] = [];
        while (Date.now() < deadline) {
          grid = await session!.capturePaneGrid();
          terminalRows = (await session!.captureFullScrollback()).split("\n");
          const quoteRows = terminalRows.filter((line) => line.startsWith(prefix));
          if (
            findFooter(grid) !== null &&
            quoteRows.length >= minimumRows &&
            terminalRows.some((line) => line.startsWith(prefix) && line.includes(lazySentinel))
          ) break;
          await new Promise((resolve) => setTimeout(resolve, 50));
        }

        const quoteRows = terminalRows.filter((line) => line.startsWith(prefix));
        expect(quoteRows.length).toBeGreaterThanOrEqual(minimumRows);
        expect(
          terminalRows.some((line) => line.startsWith(prefix) && line.includes(lazySentinel)),
        ).toBe(true);
        expect(terminalRows.join("\n")).not.toContain("> >");
        const footer = findFooter(grid);
        expect(footer).not.toBeNull();
        expect(grid[footer!.input]).toBe("┃");
      };

      await expectNestedQuote(120, 1);
      await session.resizeWindow(48, 40, 500);
      await waitForTraceCount(tracePath, "settled_reset_committed", 1);
      await expectNestedQuote(48, 2);
      await session.resizeWindow(120, 40, 500);
      await waitForTraceCount(tracePath, "settled_reset_committed", 2);
      await expectNestedQuote(120, 1);

      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "large skills menu remains canonical across shrink grow and footer settle",
    async () => {
      const roots: string[] = [];
      for (const attempt of [1, 2]) {
        roots.push(await runLargeSkillResizeAttempt(attempt));
      }
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`fx resize artifacts:\n${roots.join("\n")}`);
        console.log(
          `Cleanup: rm -rf ${roots.map(shellQuote).join(" ")}`,
        );
      }
    },
    LARGE_SKILL_TIMEOUT,
  );

  test(
    "rapid four-skill resize keeps canonical skills menu content",
    async () => {
      const results: RapidSkillAttemptResult[] = [];
      for (const delayMs of [0, 75]) {
        results.push(await runRapidSkillResizeAttempt(delayMs, 1));
      }

      results.push(await runRapidSkillResizeAttempt(125, 1));
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(
          `fx rapid resize artifacts:\n${results.map(({ root }) => root).join("\n")}`,
        );
      }
    },
    RAPID_SKILL_TIMEOUT,
  );

  test(
    "gated assistant chunks remain ordered across shrink and grow",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-gated-stream-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(stderrPath, "");
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);

      const markers = [
        "GATED_RESIZE_FIRST_CHUNK",
        "GATED_RESIZE_SECOND_CHUNK",
        "GATED_RESIZE_FINAL_CHUNK",
      ] as const;
      const gated = gatedResizeResponse(
        `${markers[0]}\n`,
        `${markers[1]}\n`,
        `${markers[2]}\n`,
      );
      const gateway = startFakeGateway([gated.response]);
      gateways.push(gateway);
      writeFileSync(
        join(root, "commands.txt"),
        [
          `cwd=${workspace}`,
          `HOME=${home}`,
          `binary=${FX_BIN}`,
          "tmux_size=120x34",
          "1. submit gated assistant request",
          "2. wait for active stream",
          "3. resize 70x24 and release second chunk before settle",
          "4. resize 120x34 and wait for committed recovery",
          "5. release final chunk and assert final order",
          "",
        ].join("\n"),
      );

      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-gated-resize-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES:
            "frame_schedule,frame_diff,frame_commit,scroll,resize,worker",
          NO_COLOR: "1",
        },
        width: 120,
        height: 34,
        stderrPath,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      await session.sendText("stream across a resize");
      await session.waitForText("Generating", 30_000);
      const activeStage = await session.captureFullScrollback();
      expect(activeStage.split(markers[0]).length - 1).toBeLessThanOrEqual(1);
      expect(activeStage).not.toContain(markers[1]);
      expect(activeStage).not.toContain(markers[2]);
      writeFileSync(join(root, "scrollback-active-stream.txt"), activeStage);

      let resizeCount = committedResizeFrameCount(tracePath);
      await session.resizeWindow(70, 24, 0);
      gated.releaseSecond();
      await session.waitForText(markers[0], 30_000);
      await waitForCommittedResizeFrame(tracePath, resizeCount);
      const shrinkStage = await session.captureFullScrollback();
      expectOrderedMarkersWithoutBlankHole(shrinkStage, markers.slice(0, 1));
      expect(shrinkStage.split(markers[1]).length - 1).toBeLessThanOrEqual(1);
      expect(shrinkStage).not.toContain(markers[2]);
      writeFileSync(join(root, "scrollback-after-shrink.txt"), shrinkStage);

      resizeCount = committedResizeFrameCount(tracePath);
      await session.resizeWindow(120, 34, 0);
      await waitForCommittedResizeFrame(tracePath, resizeCount);
      const growStage = await session.captureFullScrollback();
      expectOrderedMarkersWithoutBlankHole(growStage, markers.slice(0, 1));
      expect(growStage.split(markers[1]).length - 1).toBeLessThanOrEqual(1);
      expect(growStage).not.toContain(markers[2]);
      writeFileSync(join(root, "scrollback-after-grow.txt"), growStage);

      gated.releaseFinal();
      await session.waitForText(markers[2], 30_000);
      const finalStage = await session.captureFullScrollback();
      expectOrderedMarkersWithoutBlankHole(finalStage, markers);
      writeFileSync(join(root, "scrollback-final.txt"), finalStage);
      writeFileSync(join(root, "pane-final.txt"), `${await session.capturePane()}\n`);

      const finalGrid = await session.capturePaneGrid();
      expect(finalGrid.filter((line) => line.trim() === "┃")).toHaveLength(1);
      expect(findFooter(finalGrid)).not.toBeNull();
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain("InvalidFrameScrollPlan");
      expect(trace).not.toContain("attempt_restore outcome=error");
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      writeFileSync(
        join(root, "manifest.json"),
        `${JSON.stringify(
          {
            markers,
            stages: [
              "scrollback-active-stream.txt",
              "scrollback-after-shrink.txt",
              "scrollback-after-grow.txt",
              "scrollback-final.txt",
            ],
            pane: session.paneStatus(),
            size: session.paneSize(),
            requestCount: gateway.requests.length,
          },
          null,
          2,
        )}\n`,
      );
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`fx gated stream resize artifact:\n${root}`);
      }
    },
    60_000,
  );

  test(
    "visibly open slash picker adapts across shrink and grow without losing transcript state",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-open-picker-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(stderrPath, "");
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);
      writeFileSync(
        join(root, "commands.txt"),
        [
          `cwd=${workspace}`,
          `HOME=${home}`,
          `binary=${FX_BIN}`,
          "tmux_size=120x34",
          "1. /permissions auto",
          "2. type / and assert /help selected",
          "3. resize 70x16 while picker remains open",
          "4. resize 120x34 while picker remains open",
          "5. close picker and run /permissions ask",
          "",
        ].join("\n"),
      );

      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES:
            "frame_schedule,frame_diff,frame_commit,scroll,resize,input",
          // The selected slash row is found by its color, so this session keeps it.
          NO_COLOR: undefined,
        },
        width: 120,
        height: 34,
        stderrPath,
        minimumHistoryLines: MINIMUM_RESIZE_HISTORY_LINES,
      });
      await session.waitForComposer(10_000);
      // Two errors that stay in the transcript mark it (a setting's change shows only in the status line).
      const beforeMarker = "image file not found";
      const afterMarker = "unsupported image type";
      await session.sendText("/image /no/such/fx-resize-marker.png");
      await session.waitForText(beforeMarker, 10_000);

      await session.sendLiteral("/");
      await session.waitForText("/help", 10_000);
      await session.waitForText("/clear", 10_000);
      await waitForSelectedSlashLabel(session, "/help");
      const openStage = await waitForLiveScrollbackText(
        session,
        beforeMarker,
        10_000,
      );
      semanticMarkerRows(openStage, [beforeMarker]);
      writeFileSync(join(root, "scrollback-picker-open.txt"), openStage);

      await session.resizeWindow(70, 16, 250);
      await session.waitForText("/help", 10_000);
      await waitForSelectedSlashLabel(session, "/help");
      const shrinkStage = await session.captureFullScrollback();
      expect(shrinkStage).toMatch(/^Commands\s*$/m);
      expect(shrinkStage).toContain(`↓ ${HELP_COMMAND_COUNT - 3} more`);
      writeFileSync(join(root, "scrollback-after-shrink.txt"), shrinkStage);

      await session.resizeWindow(120, 34, 250);
      await session.waitForText("/help", 10_000);
      await waitForSelectedSlashLabel(session, "/help");
      const growStage = await waitForLiveScrollbackText(
        session,
        beforeMarker,
        10_000,
      );
      semanticMarkerRows(growStage, [beforeMarker]);
      expect(growStage).toContain(`↓ ${HELP_COMMAND_COUNT - 5} more`);
      writeFileSync(join(root, "scrollback-after-grow.txt"), growStage);

      await session.sendKeys("C-u");
      await session.sendText(`/image ${tracePath}`);
      await session.waitForText(afterMarker, 10_000);
      const finalStage = await session.captureFullScrollback();
      const markerRows = semanticMarkerRows(finalStage, [
        beforeMarker,
        afterMarker,
      ]);
      expect(markerRows[1]).toBeGreaterThan(markerRows[0]!);
      const finalLines = finalStage.split("\n");
      const blankRows = finalLines
        .slice(markerRows[0]! + 1, markerRows[1])
        .filter((line) => line.trim().length === 0);
      expect(blankRows).toHaveLength(1);
      expect(
        finalStage
          .split("\n")
          .some((line) => line.trimStart().startsWith("/image")),
      ).toBe(false);
      writeFileSync(join(root, "scrollback-final.txt"), finalStage);
      writeFileSync(join(root, "pane-final.txt"), `${await session.capturePane()}\n`);

      const finalGrid = await session.capturePaneGrid();
      expect(finalGrid.filter((line) => line.trim() === "┃")).toHaveLength(1);
      expect(findFooter(finalGrid)).not.toBeNull();
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain("InvalidFrameScrollPlan");
      expect(trace).not.toContain("attempt_restore outcome=error");
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      writeFileSync(
        join(root, "manifest.json"),
        `${JSON.stringify(
          {
            markers: [beforeMarker, afterMarker],
            selected: "/help",
            stages: [
              "scrollback-picker-open.txt",
              "scrollback-after-shrink.txt",
              "scrollback-after-grow.txt",
              "scrollback-final.txt",
            ],
            pane: session.paneStatus(),
            size: session.paneSize(),
          },
          null,
          2,
        )}\n`,
      );
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`fx open picker resize artifact:\n${root}`);
      }
    },
    60_000,
  );

  test(
    "slash picker dismissal restores the resized short transcript boundary",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-short-picker-dismissal-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      tempDirs.push(root);

      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
        },
        width: 72,
        height: 16,
        stderrPath,
      });
      await session.waitForComposer(10_000);
      const marker = "mode set to auto";
      await session.sendText("/permissions auto");
      await session.waitForText(marker, 10_000);

      await session.resizeWindow(60, 12, 500);
      const baseline = await waitForSettledFooter(session);
      const baselineFooter = findFooter(baseline)!;

      await session.sendLiteral("/mod");
      await session.waitForText("/model", 10_000);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => !pane.includes("/model"),
        10_000,
      );
      await Bun.sleep(250);

      const settled = await waitForSettledFooter(session);
      const settledFooter = findFooter(settled)!;
      expect(settledFooter).toEqual(baselineFooter);
      expect(
        settled.slice(0, settledFooter.topDivider)
          .filter((line) => line.trim().length === 0).length,
      ).toBe(
        baseline.slice(0, baselineFooter.topDivider)
          .filter((line) => line.trim().length === 0).length,
      );
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  const footerReleaseCases: Array<{
    label: string;
    width: number;
    height: number;
    surfaceMarker: string;
    edit?: string;
    editedInput: string;
    fakeModels?: boolean;
    openSurface(active: TmuxSession): Promise<void>;
  }> = [
    {
      label: "statusline",
      width: 72,
      height: 16,
      surfaceMarker: "Status line",
      editedInput: "x",
      async openSurface(active) {
        await active.sendText("/statusline");
        await active.waitForText("Status line", TIMEOUT);
        await active.sendKeys("Right");
        await active.waitForText("off  on", TIMEOUT);
        await active.sendKeys("Down");
        await active.sendKeys("Right");
      },
    },
    {
      label: "help",
      width: 72,
      height: 16,
      surfaceMarker: "enter open",
      editedInput: "x",
      async openSurface(active) {
        await active.resizeWindow(60, 12, 500);
        await active.sendText("/help");
        await active.waitForText("enter open", TIMEOUT);
      },
    },
    {
      label: "usage",
      width: 120,
      height: 36,
      surfaceMarker: "Not signed in to AI Gateway",
      editedInput: "x",
      async openSurface(active) {
        await active.sendText("/usage");
        await active.waitForText("Not signed in to AI Gateway", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
    {
      label: "model",
      width: 120,
      height: 36,
      surfaceMarker: "provider/model-a",
      editedInput: "x",
      fakeModels: true,
      async openSurface(active) {
        await active.sendText("/model");
        await active.waitForText("provider/model-a", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
    {
      label: "workspace",
      width: 120,
      height: 36,
      surfaceMarker: "Workspace",
      editedInput: "x",
      async openSurface(active) {
        await active.sendText("/workspace");
        await active.waitForText("Workspace", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
    {
      label: "file completion",
      width: 120,
      height: 36,
      surfaceMarker: "AGENTS.md",
      edit: " x",
      editedInput: "@AG x",
      async openSurface(active) {
        await active.sendLiteral("@AG");
        await active.waitForText("AGENTS.md", TIMEOUT);
        await active.resizeWindow(60, 12, 500);
      },
    },
  ];

  for (const surfaceCase of footerReleaseCases) {
    test(
      `${surfaceCase.label} release does not wait for the next edit to reflow`,
      async () => {
        const gateway = surfaceCase.fakeModels
          ? startFakeGateway([], {
              models: [{
                id: "provider/model-a",
                type: "language",
                released: 1,
                tags: ["tool-use"],
              }],
            })
          : null;
        if (gateway) gateways.push(gateway);
        const fixture = await launchRecordedSurfaceSession(
          surfaceCase.label.replaceAll(" ", "-"),
          surfaceCase.width,
          surfaceCase.height,
          gateway
            ? {
                FX_TEST_GATEWAY_MODELS_URL:
                  `${gateway.baseUrl}/coding-agent/v1/models`,
              }
            : {},
        );
        session = fixture.active;
        await surfaceCase.openSurface(session);

        await session.sendKeys("Escape");
        await session.waitForPane(
          (pane) => !pane.includes(surfaceCase.surfaceMarker),
          TIMEOUT,
        );
        await Bun.sleep(250);
        const releasedGrid = await waitForSettledFooter(session);
        const releasedFooter = findFooter(releasedGrid)!;

        await session.sendLiteral(surfaceCase.edit ?? "x");
        await session.waitForPane(
          (pane) =>
            pane.split("\n").some((line) =>
              isInputRow(line) && line.includes(surfaceCase.editedInput)
            ),
          TIMEOUT,
        );
        await Bun.sleep(150);
        const editedGrid = await waitForSettledFooter(session);
        const editedFooter = findFooter(editedGrid)!;

        expect(releasedFooter).toEqual(editedFooter);
        expect(session.paneStatus()).toEqual({ dead: false, status: null });
        expect(session.isPaneAlive()).toBe(true);
        expectEmptyStderr(fixture.stderrPath);
      },
      45_000,
    );
  }

  test(
    "workspace Add handoff suppresses only its synthetic completion row",
    async () => {
      const fixture = await launchRecordedSurfaceSession(
        "workspace-add",
        120,
        36,
      );
      session = fixture.active;
      await session.sendText("/workspace");
      await session.waitForText("Workspace", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) =>
          pane.split("\n").some((line) =>
            isInputRow(line) && line.includes("/workspace add")
          ),
        TIMEOUT,
      );
      await Bun.sleep(150);
      const handoffGrid = await session.capturePaneGrid();
      expect(handoffGrid.some((line) => line.trim() === "add")).toBe(false);

      await session.sendKeys("C-u");
      await session.sendLiteral("/workspace add ");
      await session.waitForPane(
        (pane) => pane.split("\n").some((line) => line.trim() === "add"),
        TIMEOUT,
      );
      const directGrid = await session.capturePaneGrid();
      expect(directGrid.some((line) => line.trim() === "add")).toBe(true);
      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) =>
          pane.split("\n").every((line) => line.trim() !== "add") &&
          pane.split("\n").some((line) =>
            isInputRow(line) && line.includes("/workspace add")
          ),
        TIMEOUT,
      );
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(fixture.stderrPath);
    },
    45_000,
  );

  test(
    "wide user card survives resize without splitting a terminal cell",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-wide-user-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      const panePath = join(root, "pane-final.txt");
      const scrollbackPath = join(root, "scrollback-final.txt");
      const statusPath = join(root, "pane-status.json");
      mkdirSync(home, { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      writeFileSync(
        join(root, "commands.txt"),
        [
          `cwd=${workspace}`,
          `HOME=${home}`,
          `binary=${FX_BIN}`,
          "tmux_size=80x24",
          "resize=40x18",
          "prompt=34 ASCII cells + U+754C + U+1F642",
          "",
        ].join("\n"),
      );
      if (!KEEP_LARGE_SKILL_ARTIFACTS) tempDirs.push(root);

      const response = "wide user resize response complete";
      const prompt = `${"a".repeat(34)}界🙂`;
      const gateway = startFakeGateway([
        fakeGatewayFinalText(response),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-wide-user-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "render,resize,transcript,input,worker",
          TMUX: undefined,
        },
        width: 80,
        height: 24,
        stderrPath,
        remainOnExit: true,
        minimumHistoryLines: 1_000,
      });
      await session.waitForComposer(10_000);
      await session.resizeWindow(40, 18, 500);
      await session.sendLiteral(prompt);
      await session.sendKeys("Enter");
      const scrollback = await waitForLiveScrollbackText(
        session,
        response,
        30_000,
      );

      const pane = await session.capturePane();
      const status = session.paneStatus();
      writeFileSync(panePath, `${pane}\n`);
      writeFileSync(scrollbackPath, scrollback);
      writeFileSync(
        statusPath,
        `${JSON.stringify(
          {
            pane: status,
            size: session.paneSize(),
            alive: session.isPaneAlive(),
          },
          null,
          2,
        )}\n`,
      );

      expect(status).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expect(scrollback).toContain(response);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(tracePath, "utf8")).not.toContain(
        "WideCellInvariantViolation",
      );
      expect(existsSync(tapePath)).toBe(true);
      expect(readFileSync(tapePath).byteLength).toBeGreaterThan(0);
      if (KEEP_LARGE_SKILL_ARTIFACTS) {
        console.log(`fx wide-user resize artifact:\n${root}`);
      }
    },
    TIMEOUT,
  );

  test(
    "shrink: footer block is well-formed at new size",
    async () => {
      session = await launchAt(120, 40);
      await session.resizeWindow(60, 20);

      const grid = await session.capturePaneGrid();
      expect(grid.length).toBeGreaterThan(0);
      const footer = findFooter(grid);
      expect(footer).not.toBeNull();
      expect(isInputRow(grid[footer!.input]!)).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "height shrink: footer block remains well-formed",
    async () => {
      session = await launchAt(100, 40);
      await session.resizeWindow(100, 18);

      const grid = await session.capturePaneGrid();
      expect(grid.length).toBeGreaterThan(0);
      expect(findFooterBlocks(grid)).toHaveLength(1);
    },
    TIMEOUT,
  );

  test(
    "typed input survives a shrink and stays visible",
    async () => {
      session = await launchAt(120, 40);
      await session.sendKeys("-l 'resize-marker-alpha'");
      await session.waitForText("resize-marker-alpha", 5_000);
      await session.resizeWindow(80, 30);

      const grid = await waitForSettledFooter(session);
      const combined = grid.join("\n");
      expect(combined).toContain("resize-marker-alpha");
      expect(findFooter(grid)).not.toBeNull();
    },
    TIMEOUT,
  );

  test(
    "active multiline footer survives resize",
    async () => {
      session = await launchAt(120, 40);
      await session.sendKeys("-l 'resize-footer-alpha resize-footer-beta resize-footer-gamma resize-footer-delta resize-footer-epsilon'");
      await session.waitForText("resize-footer-epsilon", 5_000);
      await session.resizeWindow(70, 24);

      const grid = await waitForSettledFooter(session);
      const combined = grid.join("\n");
      expect(combined).toContain("resize-footer");
      expect(findFooterBlocks(grid)).toHaveLength(1);
    },
    TIMEOUT,
  );

  test(
    "active hard-newline input survives tiny valid resize",
    async () => {
      const stderrPath = createStderrPath("active-hard");
      const first = "FX_HARD_ROW_ALPHA";
      const second = "FX_HARD_ROW_BETA";
      session = await launchAt(80, 24, { stderrPath });
      await enterHardNewlineInput(session, first, second);

      await session.resizeWindow(8, 6, 500);

      expect(session.paneStatus().dead).toBe(false);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
      await recoverActiveInput(session, [first, second]);
    },
    TIMEOUT,
  );

  test(
    "active soft-wrapped input survives tiny valid resize",
    async () => {
      const stderrPath = createStderrPath("active-soft");
      const first = "FX_SOFT_START";
      const second = "FX_SOFT_END";
      const input = `${first} ${"filler ".repeat(16)}${second}`;
      session = await launchAt(80, 24, { stderrPath });
      await session.sendLiteral(input);
      await waitForMarkersOnDistinctRows(session, first, second);

      await session.resizeWindow(8, 6, 500);

      expect(session.paneStatus().dead).toBe(false);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
      await recoverActiveInput(session, [first, second]);
    },
    TIMEOUT,
  );

  test(
    "active hard-newline input follows height-four recovery",
    async () => {
      const stderrPath = createStderrPath("active-height-four");
      const first = "FX_HARD_4_ROW_ALPHA";
      const second = "FX_HARD_4_ROW_BETA";
      session = await launchAt(80, 24, { stderrPath });
      await enterHardNewlineInput(session, first, second);

      await session.resizeWindow(8, 4, 500);

      expect(session.paneStatus().dead).toBe(false);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
      await recoverActiveInput(session, [first, second]);
    },
    TIMEOUT,
  );

  test(
    "active hard-newline input renders normally at height nine",
    async () => {
      const stderrPath = createStderrPath("active-height-nine");
      const first = "FX_HARD_9_ROW_ALPHA";
      const second = "FX_HARD_9_ROW_BETA";
      session = await launchAt(80, 24, { stderrPath });
      await enterHardNewlineInput(session, first, second);

      await session.resizeWindow(8, 9, 500);

      expect(session.paneStatus().dead).toBe(false);
      expect(session.isPaneAlive()).toBe(true);
      const tinyGrid = await session.capturePaneGrid();
      expect(tinyGrid.some(isInputRow)).toBe(true);
      expectEmptyStderr(stderrPath);
      await recoverActiveInput(session, [first, second]);
    },
    TIMEOUT,
  );

  test(
    "active file approval keeps canonical copy and selection across resize",
    async () => {
      const root = createFileApprovalRoot();
      const gateway = startFileApprovalGateway();
      const stderrPath = join(root.root, "stderr.txt");
      const tapePath = join(root.root, "active-file-approval.fxtape");
      writeFileSync(stderrPath, "");
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: "fake-resize-file-approval-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          NO_COLOR: "1",
        },
        stderrPath,
        width: 80,
        height: 24,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Create the resize fixture.");
      await session.waitForText(FILE_APPROVAL_QUESTION, TIMEOUT);
      let fullBlock = findActiveFileApprovalBlock(
        await session.capturePaneGrid(),
      );
      expect(fullBlock).not.toBeNull();
      expect(fullBlock!.text).toContain("Permission needed · Review change");
      expect(fullBlock!.text).toContain("Write · +9  -0");
      expect(fullBlock!.text).toContain("resize-approved.txt");
      expect(fullBlock!.text).toContain("Apply once");
      expect(fullBlock!.text).toContain(
        "Apply + allow workspace file access for this session",
      );
      expect(fullBlock!.text).toContain("Don't apply");
      expect(fullBlock!.text).toContain("+ preview-nine");
      await session.sendKeys("Right");
      await session.sendKeys("Right");

      await session.resizeWindow(80, 6, 500);
      let pane = await session.waitForText("❯ 3  Don't apply", 5_000);
      expect(pane).toContain("1  Apply once");
      expect(pane).toContain(
        "2  Apply + allow workspace file access for this session",
      );
      expect(pane).not.toContain(FILE_APPROVAL_QUESTION);

      await session.resizeWindow(80, 8, 500);
      pane = await session.waitForText(FILE_APPROVAL_QUESTION, 5_000);
      expect(pane).toContain("resize-approved.txt");
      expect(pane).toContain("❯ 3  Don't apply");
      expect(pane).toContain("1  Apply once");
      expect(pane).toContain(
        "2  Apply + allow workspace file access for this session",
      );
      expect(pane).not.toContain("1Y");
      expect(pane).not.toContain("2A");
      expect(pane).not.toContain("3N");

      for (const height of [9, 11, 13]) {
        await session.resizeWindow(80, height, 500);
        pane = await session.waitForText("❯ 3  Don't apply", 5_000);
        expect(pane).toContain("Apply once");
        expect(pane).toContain(
          "Apply + allow workspace file access for this session",
        );
        expect(pane).not.toContain("1Y");
        expect(pane).not.toContain("2A");
        expect(pane).not.toContain("3N");
      }

      await session.resizeWindow(80, 17, 500);
      pane = await session.waitForText("1–3 choose", 5_000);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).toContain("resize-approved.txt");
      expect(pane).toContain("+ preview-nine");
      expect(pane).toContain("wheel scroll");
      expect(pane).not.toContain("omitted");
      fullBlock = findActiveFileApprovalBlock(await session.capturePaneGrid());
      expect(fullBlock).not.toBeNull();
      expect(
        fullBlock!.lines.filter((row) => row.includes("❯ 3  Don't apply")),
      ).toHaveLength(1);

      for (let index = 0; index < 2; index++) {
        await session.sendHexBytes([
          "1b", "5b", "3c", "36", "34", "3b", "31", "3b", "31", "4d",
        ]);
      }
      pane = await session.waitForText("+ preview-one", 5_000);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).not.toContain("❯ 3  Don't apply");

      await session.resizeWindow(70, 17, 500);
      pane = await session.waitForText("+ preview-one", 5_000);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).not.toContain("❯ 3  Don't apply");
      const approvalFrames = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString();
      expect(countOccurrences(approvalFrames, "\x1b[?1049h")).toBe(1);
      expect(countOccurrences(approvalFrames, "\x1b[?1049l")).toBe(0);

      await session.sendKeys("Enter");
      await session.waitForText("resize denial complete", TIMEOUT);

      const resolvedFrames = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString();
      expect(countOccurrences(resolvedFrames, "\x1b[?1049h")).toBe(1);
      expect(countOccurrences(resolvedFrames, "\x1b[?1049l")).toBe(1);

      expect(existsSync(join(root.workspace, "resize-approved.txt"))).toBe(false);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "file approval affirmative enter waits for the resized frame to commit",
    async () => {
      const root = createFileApprovalRoot();
      const target = join(root.workspace, "resize-gated.txt");
      const content = [
        "gate-one",
        "gate-two",
        "gate-three",
        "gate-four",
        "gate-five",
        "gate-six",
        "gate-seven",
        "",
      ].join("\n");
      const gateway = startFakeGateway([
        fakeGatewayToolCall("resize_gate_1", "write_file", {
          path: "resize-gated.txt",
          content,
        }),
        fakeGatewayFinalText("resize approval complete"),
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "resize-gated-stderr.txt");
      writeFileSync(stderrPath, "");
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: "fake-resize-gate-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          NO_COLOR: "1",
        },
        stderrPath,
        width: 80,
        height: 24,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Create the resize-gated fixture.");
      await session.waitForText(FILE_APPROVAL_QUESTION, TIMEOUT);

      await session.resizeWindow(80, 6, 500);
      let pane = await session.waitForText(
        "❯ ! 1  Apply once · resize to review",
        5_000,
      );
      await session.sendKeys("Enter");
      await new Promise((resolve) => setTimeout(resolve, 300));
      pane = await session.capturePane();
      expect(pane).toContain("❯ ! 1  Apply once · resize to review");
      expect(existsSync(target)).toBe(false);

      session.run([
        "resize-window",
        "-t",
        session.name,
        "-x",
        "80",
        "-y",
        "8",
        ";",
        "send-keys",
        "-t",
        session.name,
        "Enter",
      ]);
      await new Promise((resolve) => setTimeout(resolve, 300));
      pane = await session.capturePane();
      expect(existsSync(target)).toBe(false);
      expect(pane).toContain(FILE_APPROVAL_QUESTION);
      expect(pane).toContain("❯ 1  Apply once");

      pane = await session.waitForText(FILE_APPROVAL_QUESTION, 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("resize approval complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe(content);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "file approval commits a later resize after affirmative acceptance",
    async () => {
      const root = createFileApprovalRoot();
      const target = join(root.workspace, "resize-after-approval.txt");
      const content = "accepted-before-resize\n";
      let releaseFinalResponse!: () => void;
      const finalResponseReady = new Promise<void>((resolve) => {
        releaseFinalResponse = () => resolve();
      });
      const gateway = startFakeGateway([
        fakeGatewayToolCall("resize_after_approval_1", "write_file", {
          path: "resize-after-approval.txt",
          content,
        }),
        async () => {
          await finalResponseReady;
          return fakeGatewayFinalText("post-approval resize complete");
        },
      ]);
      gateways.push(gateway);
      const stderrPath = join(root.root, "resize-after-approval-stderr.txt");
      const tracePath = join(root.root, "resize-after-approval-trace.log");
      writeFileSync(stderrPath, "");
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: "fake-post-approval-resize-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "frame_schedule",
          NO_COLOR: "1",
        },
        stderrPath,
        width: 80,
        height: 24,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Create the post-approval resize fixture.");
      await session.waitForText(FILE_APPROVAL_QUESTION, TIMEOUT);
      await session.sendKeys("Enter");
      await waitForGatewayRequestCount(gateway, 2);

      expect(readFileSync(target, "utf8")).toBe(content);
      const resizeFramesBefore = committedResizeFrameCount(tracePath);

      await session.resizeWindow(60, 18, 500);
      await waitForCommittedResizeFrame(tracePath, resizeFramesBefore);

      expect(session.paneSize()).toEqual({ cols: 60, rows: 18 });
      expect(session.paneStatus().dead).toBe(false);
      expect(session.isPaneAlive()).toBe(true);
      const grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("┃ Create the post-approval resize fixture.");
      expect(grid.join("\n")).not.toContain(FILE_APPROVAL_QUESTION);

      releaseFinalResponse();
      await session.waitForText("post-approval resize complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe(content);
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "active activity survives resize",
    async () => {
      const gated = gatedResizeResponse(
        "resize_activity_started\n",
        "resize_activity_continued\n",
        "resize_activity_done\n",
      );
      const gateway = startFakeGateway([gated.response]);
      gateways.push(gateway);
      const launched = await launchRecordedSurfaceSession(
        "active-activity",
        120,
        40,
        {
          AI_GATEWAY_API_KEY: "fake-resize-activity-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GATEWAY_CREDITS_URL: undefined,
          FX_MODEL: FAKE_GATEWAY_MODEL,
        },
      );
      session = launched.active;
      await session.sendText("Reply with exactly resize_activity_done.");
      await waitForGatewayRequestCount(gateway, 1);
      await session.waitForText("Generating", TIMEOUT);
      await session.resizeWindow(90, 30, 500);

      const grid = await waitForSettledFooter(session);
      expect(session.isAlive()).toBe(true);
      expect(findFooter(grid)).not.toBeNull();
      expect(gateway.requests).toHaveLength(1);

      gated.releaseSecond();
      gated.releaseFinal();
      await session.waitForText("resize_activity_done", TIMEOUT);
      expectEmptyStderr(launched.stderrPath);
    },
    90_000,
  );

  test(
    "resize keeps the current composer at the new terminal width",
    async () => {
      session = await launchAt(120, 40);
      await session.resizeWindow(80, 30);

      const grid = await waitForSettledFooter(session);
      expect(session.paneSize()).toEqual({ cols: 80, rows: 30 });
      const footer = findFooter(grid);
      expect(footer).not.toBeNull();
      expect(grid[footer!.input]).toBe("┃");
    },
    TIMEOUT,
  );

  test(
    "resize does not leave stale divider lines from the old size",
    async () => {
      session = await launchAt(120, 40);
      await session.resizeWindow(80, 30);
      await new Promise((r) => setTimeout(r, 300));

      const grid = await session.capturePaneGrid();
      const dividerWidths = grid.filter(isDividerRow).map((line) => line.length);
      expect(dividerWidths.length).toBeLessThanOrEqual(3);
      for (const w of dividerWidths) {
        expect(w).toBeGreaterThanOrEqual(60);
        expect(w).toBeLessThanOrEqual(80);
      }
    },
    TIMEOUT,
  );

  test(
    "resize below footer_rows does not crash the app",
    async () => {
      session = await launchAt(120, 40);
      await session.sendKeys("invalid-dim-recovery");
      await session.resizeWindow(40, 3, 400);
      expect(session.isAlive()).toBe(true);

      await session.resizeWindow(100, 30, 500);
      const grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain("invalid-dim-recovery");
      expect(findFooterBlocks(grid)).toHaveLength(1);
    },
    TIMEOUT,
  );

  test(
    "rapid resize storm settles into exactly one footer",
    async () => {
      session = await launchAt(120, 40);
      await session.resizeWindow(110, 38, 20);
      await session.resizeWindow(100, 36, 20);
      await session.resizeWindow(90, 34, 20);
      await session.resizeWindow(80, 32, 400);

      expect(session.isAlive()).toBe(true);
      const grid = await waitForSettledFooter(session);
      expect(findFooterBlocks(grid)).toHaveLength(1);
    },
    TIMEOUT,
  );

  test(
    "/help remains usable after resize and /quit exits",
    async () => {
      session = await launchAt(120, 40);
      await session.sendText("/help");
      await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, 5_000);
      await session.resizeWindow(76, 24, 400);

      const grid = await session.capturePaneGrid();
      expect(grid.join("\n")).toContain(`Commands ${HELP_COMMAND_COUNT}`);
      expect(findInlineHelpPicker(grid)).not.toBeNull();

      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("enter open"), 5_000);
      await session.waitForStableComposer(5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test(
    "resize replay keeps one startup banner in full scrollback",
    async () => {
      session = await launchAt(120, 40);
      await session.sendText("/help");
      await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, 5_000);

      const captureScrollback = () =>
        session!.run(["capture-pane", "-t", session!.name, "-p", "-S", "-"], {
          encoding: "utf8",
          stdio: "pipe",
        });
      const expectHelpCatalog = (grid: string[]) => {
        expect(grid.join("\n")).toContain(`Commands ${HELP_COMMAND_COUNT}`);
        expect(findInlineHelpPicker(grid)).not.toBeNull();
      };

      await session.resizeWindow(72, 20, 500);
      expectHelpCatalog(await session.capturePaneGrid());

      await session.resizeWindow(140, 45, 500);
      expectHelpCatalog(await session.capturePaneGrid());

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => hasEmptyComposer(pane) && !pane.includes("enter open"),
        5_000,
      );
      const restored = captureScrollback();
      expect(restored.match(/𝒇x v\d+\.\d+\.\d+\b/g)).toHaveLength(1);
      expect(restored.match(/Run \/help for commands/g)).toHaveLength(1);
      expect(restored).not.toContain(`Commands ${HELP_COMMAND_COUNT}`);
      expect(findFooter(await session.capturePaneGrid())).not.toBeNull();
    },
    TIMEOUT,
  );

  test(
    "grow with immediate input retains pre-paint resize reconciliation",
    async () => {
      const root = realpathSync(
        mkdtempSync(join(tmpdir(), "fx-resize-prepaint-input-")),
      );
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      const replayDir = join(root, "replay");
      const preFxMarker = "PRE_FX_RESIZE_PREPAINT_7319";
      const firstMarker = "RESIZE_PREPAINT_TURN_A_COMPLETE";
      const secondMarker = "RESIZE_PREPAINT_TURN_B_COMPLETE";
      const launchCommand =
        `printf ${shellQuote(`${preFxMarker}\n`)}; exec ${shellQuote(FX_BIN)}`;
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      tempDirs.push(root);
      const gateway = startFakeGateway([
        fakeGatewayFinalText(
          `${"alpha response wraps across the medium terminal width ".repeat(5)}${firstMarker}`,
        ),
        fakeGatewayFinalText(
          `${"beta response also wraps across the medium terminal width ".repeat(5)}${secondMarker}`,
        ),
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        cmd: `/bin/sh -c ${shellQuote(launchCommand)}`,
        cwd: workspace,
        width: 80,
        height: 24,
        stderrPath,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES:
            "frame_schedule,frame_plan,frame_diff,frame_commit,scroll,resize,input,worker",
          NO_COLOR: "1",
        },
      });
      await session.waitForComposer(10_000);

      await session.sendText(
        "first medium width turn with enough words to wrap the user card before resize",
      );
      await session.waitForReplyAndTurnEnd(firstMarker, TIMEOUT);
      await session.sendText(
        "second medium width turn with enough words to wrap the user card before resize",
      );
      await session.waitForReplyAndTurnEnd(secondMarker, TIMEOUT);
      await session.waitForStableComposer(10_000);
      await waitForGatewayRequestCount(gateway, 2);

      const beforeResizeLine = readTraceLines(tracePath).length - 1;
      const beforeResizeFrame = (await readWholeTape(tapePath, TIMEOUT)).length;
      const paneTty = session.run(
        ["display-message", "-p", "-t", session.name, "#{pane_tty}"],
        { encoding: "utf8", stdio: "pipe" },
      ).trim();
      // Drift the terminal position without updating fx's shadow grid. Tmux
      // can then answer the resize probe while reconciliation is still blocked.
      writeFileSync(paneTty, "\x1b[3A");
      await session.resizeWindow(120, 40, 0);
      session.run(["send-keys", "-t", session.name, "-l", "x"], {
        stdio: "pipe",
      });

      const resizeCycle = await waitForResizeCycle(
        tracePath,
        beforeResizeLine,
        (cycle) =>
          cycle.newSize.cols === 120 &&
          cycle.newSize.rows === 40 &&
          cycle.historyRowDelta !== 0,
        60_000,
      );
      expect(resizeCycle.historyRowDelta).not.toBe(0);
      const requestLine = readTraceLines(tracePath).find(
        (line, index) =>
          index > beforeResizeLine &&
          line.includes("cursor_measure_requested protocol=ansi_tagged"),
      );
      expect(requestLine).toBeDefined();
      expect(signedTraceField(requestLine!, "expected_reflow_row"))
        .toBeGreaterThan(3);
      await waitForTraceText(tracePath, "settled_reset_committed");
      const finalGrid = await session.capturePaneGrid();
      const finalFooter = findFooter(finalGrid);
      expect(finalFooter).not.toBeNull();
      expect(finalGrid[finalFooter!.input]).toContain("┃ x");

      const resizeLines = readTraceLines(tracePath);
      const signalIndex = resizeLines.findIndex(
        (line, index) =>
          index >= beforeResizeLine && line.includes("resize_block begin"),
      );
      const queryIndex = resizeLines.findIndex(
        (line, index) =>
          index > signalIndex && line.includes("cursor_measure_requested"),
      );
      const liveApplyIndex = resizeLines.findIndex(
        (line, index) =>
          index > queryIndex &&
          line.includes("[resize] apply ") &&
          line.includes("settled=false"),
      );
      expect(signalIndex).toBeGreaterThanOrEqual(beforeResizeLine);
      expect(queryIndex).toBeGreaterThan(signalIndex);
      expect(liveApplyIndex).toBeGreaterThan(queryIndex);
      expect(
        resizeLines
          .slice(signalIndex + 1, liveApplyIndex)
          .some((line) => line.includes("attempt_end outcome=committed")),
      ).toBe(false);

      const resizeTapeFrames = await waitForResizeAndInputTapeFrames(
        tapePath,
        beforeResizeFrame,
        Buffer.from("x"),
      );
      const resizeFrameIndex = resizeTapeFrames.findIndex((frame) => frame.kind === 3);
      const inputFrameIndex = resizeTapeFrames.findIndex(
        (frame) => frame.kind === 2 && frame.payload.includes(Buffer.from("x")),
      );
      expect(resizeFrameIndex).toBeGreaterThanOrEqual(0);
      expect(inputFrameIndex).toBeGreaterThanOrEqual(0);

      execFxSync(["replay", tapePath, "--frames-dir", replayDir], {
        cwd: workspace,
        stdio: "pipe",
      });
      const gridPaths = readdirSync(join(replayDir, "frames"))
        .filter((name) => name.endsWith(".grid.txt"))
        .sort()
        .map((name) => join(replayDir, "frames", name));
      const replayFrames = gridPaths.map((gridPath) => ({
        grid: readFileSync(gridPath, "utf8"),
        metadata: JSON.parse(
          readFileSync(gridPath.replace(".grid.txt", ".json"), "utf8"),
        ) as {
          cursor: { row: number; col: number; visible: boolean };
          footer_candidates: Array<{ input: number }>;
        },
      }));
      const firstInputFrame = replayFrames.find(
        (frame) =>
          frame.grid.includes("┃ x") && frame.metadata.cursor.visible,
      );
      const finalFooterFrame = replayFrames.findLast(
        (frame) => frame.metadata.cursor.visible,
      );
      expect(firstInputFrame).toBeDefined();
      expect(finalFooterFrame).toBeDefined();
      expect(firstInputFrame!.metadata.cursor.row).toBe(
        finalFooterFrame!.metadata.cursor.row,
      );
      expect(finalFooterFrame!.metadata.cursor.row).toBe(finalFooter!.input + 1);

      const visibleViewport = finalGrid.join("\n");
      expect(countOccurrences(visibleViewport, firstMarker)).toBe(1);
      expect(countOccurrences(visibleViewport, secondMarker)).toBe(1);
      expect(countOccurrences(visibleViewport, "┃ x")).toBe(1);
      expect(visibleViewport).not.toContain(preFxMarker);
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "settled resize preserves a multi-megabyte bracketed paste byte-for-byte",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "fx-resize-large-paste-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "trace.log");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("large paste resize complete"),
      ], { models: [{
        id: FAKE_GATEWAY_MODEL,
        type: "language",
        tags: ["tool-use"],
        context_window: 16_000_000,
        max_tokens: 64_000,
      }] });
      gateways.push(gateway);

      session = await createResizeSession({
        width: 120,
        height: 40,
        stderrPath,
        env: {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input,worker,resize",
        },
      });
      await session.waitForComposer(10_000);

      await session.sendHexBytes(["1b", "5b", "32", "30", "30", "7e"]);
      const payload = "x".repeat(5_000_000);
      const buffer = `${session.name}-large-paste`;
      session.run(["load-buffer", "-b", buffer, "-"], {
        input: payload,
        stdio: ["pipe", "pipe", "pipe"],
      });
      session.run([
        "paste-buffer",
        ...tmuxRawPasteFlags(),
        "-d",
        "-b",
        buffer,
        "-t",
        session.name,
      ]);

      await session.resizeWindow(90, 28, 500);
      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      await waitForTraceText(
        tracePath,
        `paste end owner=composer bytes=${payload.length}`,
        60_000,
      );
      await session.sendKeys("Enter");

      expect(await waitForQueuedPromptBytes(tracePath, 60_000)).toBe(
        payload.length,
      );
      expect(await waitForSubmittedUserText(gateway, tracePath, stderrPath))
        .toBe(payload);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "tmux resize preserves column-one CPR-shaped paste bytes in the submitted prompt",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "fx-resize-cpr-paste-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "trace.log");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("CPR-shaped paste resize complete"),
      ], { models: [{
        id: FAKE_GATEWAY_MODEL,
        type: "language",
        tags: ["tool-use"],
        context_window: 16_000_000,
        max_tokens: 64_000,
      }] });
      gateways.push(gateway);

      session = await createResizeSession({
        width: 120,
        height: 40,
        stderrPath,
        env: {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input,worker,resize",
        },
      });
      await session.waitForComposer(10_000);

      await session.sendHexBytes(["1b", "5b", "32", "30", "30", "7e"]);
      await waitForTraceText(tracePath, "paste begin owner=composer");
      await session.resizeWindow(90, 28, 0);
      const targetBytes = 5_000_000;
      const cprPattern = "\x1b[1;1R";
      const patternBytes = Buffer.byteLength(cprPattern);
      const rawPayload =
        cprPattern.repeat(Math.floor(targetBytes / patternBytes)) +
        "x".repeat(targetBytes % patternBytes);
      const expectedPrompt = rawPayload.replaceAll("\x1b", "");
      expect(Buffer.byteLength(rawPayload)).toBe(targetBytes);

      const buffer = `${session.name}-cpr-paste`;
      session.run(["load-buffer", "-b", buffer, "-"], {
        input: rawPayload,
        stdio: ["pipe", "pipe", "pipe"],
      });
      session.run([
        "paste-buffer",
        ...tmuxRawPasteFlags(),
        "-d",
        "-b",
        buffer,
        "-t",
        session.name,
      ]);

      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      const completedPasteTrace = await waitForTraceText(
        tracePath,
        `paste end owner=composer bytes=${Buffer.byteLength(expectedPrompt)}`,
        60_000,
      );
      const pasteEndIndex = completedPasteTrace.indexOf(
        "paste end owner=composer",
      );
      expect(completedPasteTrace.slice(0, pasteEndIndex)).not.toContain(
        "cursor_measure_requested",
      );
      await session.sendKeys("Enter");

      await waitForTraceText(
        tracePath,
        "cursor_measure_requested protocol=ansi_tagged",
      );
      expect(await waitForQueuedPromptBytes(tracePath, 60_000)).toBe(
        Buffer.byteLength(expectedPrompt),
      );
      expect(
        await waitForSubmittedUserText(gateway, tracePath, stderrPath),
      ).toBe(expectedPrompt);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "probe-first resize keeps a terminal reply paste-owned",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "fx-resize-cpr-paste-late-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "trace.log");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("Late CPR-shaped paste resize complete"),
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        width: 120,
        height: 40,
        stderrPath,
        env: {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input,worker,resize",
          TMUX: undefined,
        },
      });
      await session.waitForComposer(10_000);

      const traceStartByte = existsSync(tracePath)
        ? readFileSync(tracePath).byteLength + 1
        : 1;
      const pasteStartInjector = Bun.spawn([
        "/bin/sh",
        "-c",
        [
          "needle=$1; trace=$2; target=$3; offset=$4; shift 4",
          "attempt=0",
          "until tail -c +\"$offset\" \"$trace\" 2>/dev/null | grep -Fq -- \"$needle\"; do",
          "  attempt=$((attempt + 1))",
          "  [ \"$attempt\" -ge 2000 ] && exit 124",
          "  sleep 0.005",
          "done",
          `exec ${tmuxShellCommand(["send-keys", "-t", shellWord('"$target"'), "-H", shellWord('"$@"')], session.server)}`,
        ].join("\n"),
        "inject-paste-start",
        "cursor_measure_requested protocol=private",
        tracePath,
        session.name,
        String(traceStartByte),
        "1b",
        "5b",
        "32",
        "30",
        "30",
        "7e",
      ], {
        stdout: "ignore",
        stderr: "pipe",
      });
      try {
        await session.resizeWindow(90, 28, 0);
        const injectorExit = await pasteStartInjector.exited;
        if (injectorExit !== 0) {
          const injectorStderr = await new Response(
            pasteStartInjector.stderr,
          ).text();
          throw new Error(
            `paste-start injector exited ${injectorExit}: ${injectorStderr}`,
          );
        }
      } finally {
        if (pasteStartInjector.exitCode === null) pasteStartInjector.kill();
      }
      const pausedTrace = await waitForTraceText(
        tracePath,
        "cursor_measure_paused reason=paste_start",
      );
      expect(pausedTrace.indexOf("cursor_measure_requested protocol=private"))
        .toBeLessThan(pausedTrace.indexOf("cursor_measure_paused reason=paste_start"));
      const cursor = session.cursorPosition();
      const delayedReply = Buffer.from(
        `\x1b[?${cursor.row + 1};1R\x1b[?${cursor.row + 1};2R`,
      );
      const expectedPrompt = `before${delayedReply.toString().replaceAll("\x1b", "")}after`;
      await session.sendLiteral("before");
      sendRawTmuxBytes(session, "in-paste-cpr", delayedReply);
      await session.sendLiteral("after");
      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      const completedPasteTrace = await waitForTraceText(
        tracePath,
        `paste end owner=composer bytes=${Buffer.byteLength(expectedPrompt)}`,
      );
      const pasteEndIndex = completedPasteTrace.indexOf(
        "paste end owner=composer",
      );
      expect(completedPasteTrace.slice(0, pasteEndIndex)).not.toContain(
        "cursor_measure expected_reflow_row=",
      );
      await session.sendKeys("Enter");

      expect(await waitForQueuedPromptBytes(tracePath, 60_000)).toBe(
        Buffer.byteLength(expectedPrompt),
      );
      expect(
        await waitForSubmittedUserText(gateway, tracePath, stderrPath),
      ).toBe(expectedPrompt);
      expect(findFooter(await session.capturePaneGrid())).not.toBeNull();
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "timed-out cursor probe does not leak a partial private CSI into later paste",
    async () => {
      const dir = mkdtempSync(join(tmpdir(), "fx-resize-probe-timeout-"));
      tempDirs.push(dir);
      const tracePath = join(dir, "trace.log");
      const stderrPath = join(dir, "stderr.log");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("probe timeout complete"),
      ]);
      gateways.push(gateway);

      session = await createResizeSession({
        width: 120,
        height: 40,
        stderrPath,
        env: {
          AI_GATEWAY_API_KEY: "test-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input,worker,resize",
          TMUX: undefined,
        },
      });
      await session.waitForComposer(10_000);

      await session.resizeWindow(90, 28, 0);
      await waitForTraceText(
        tracePath,
        "cursor_measure_requested protocol=private",
      );

      await session.sendHexBytes(["1b", "5b", "3f", "31", "32"]);
      await waitForTraceText(tracePath, "cursor_measure_failed err=Timeout");
      await session.sendHexBytes(["1b", "5b", "32", "30", "30", "7e"]);
      await session.sendLiteral("kept");
      await session.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
      await session.sendKeys("Enter");

      expect(await waitForQueuedPromptBytes(tracePath)).toBe(4);
      expect(
        await waitForSubmittedUserText(gateway, tracePath, stderrPath),
      ).toBe("kept");
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "launch keeps the shell's rows on screen and out of scrollback, even with an old startup_scrollback setting",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-launch-keeps-shell-rows-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const shellRows = ["SHELL_ROW_ONE_4410", "SHELL_ROW_TWO_4410", "SHELL_ROW_THREE_4410"];
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ startup_scrollback: true }));
      writeFileSync(stderrPath, "");
      tempDirs.push(root);
      session = await createResizeSession({
        cmd: `sh -c ${shellQuote(`printf '${shellRows.join("\\n")}\\n'; exec ${shellQuote(FX_BIN)}`)}`,
        cwd: workspace,
        env: { HOME: home },
        stderrPath,
        width: 120,
        height: 40,
      });
      await session.waitForComposer(10_000);
      await session.waitForText("Run /help for commands", 10_000);

      const grid = await session.capturePaneGrid();
      expect(grid.slice(0, shellRows.length), grid.join("\n")).toEqual(shellRows);
      const headerRow = grid.findIndex((row) => row.includes("Run /help for commands"));
      expect(headerRow, grid.join("\n")).toBeGreaterThanOrEqual(shellRows.length);

      // Nothing moved into tmux's history, so the full capture begins with the
      // shell's first row, the same as the screen.
      const scrollback = (await session.captureFullScrollback()).split("\n");
      expect(scrollback[0], scrollback.join("\n")).toBe(shellRows[0]);
      for (const row of shellRows) {
        expect(scrollback.filter((line) => line === row)).toHaveLength(1);
      }
      expectEmptyStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "settled resize clears pre-fx scrollback",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-resize-history-reset-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const marker = "PRE_FX_MARKER_6179";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
      tempDirs.push(root);
      session = await createResizeSession({
        cmd: `sh -c ${shellQuote(`printf '${marker}\\n'; exec ${shellQuote(FX_BIN)}`)}`,
        cwd: workspace,
        env: { HOME: home },
        width: 120,
        height: 40,
      });
      await session.waitForComposer(10_000);
      expect(await session.captureFullScrollback()).toContain(marker);

      await session.sendText("/help");
      await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, 5_000);
      await session.resizeWindow(84, 28, 500);

      const catalog = await session.capturePaneGrid();
      expect(catalog.join("\n")).not.toContain(marker);
      expect(findInlineHelpPicker(catalog)).not.toBeNull();

      await session.sendKeys("Escape");
      await session.waitForPane(
        (pane) => hasEmptyComposer(pane) && !pane.includes("enter open"),
        5_000,
      );
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain(marker);
      expect(scrollback).not.toContain(`Commands ${HELP_COMMAND_COUNT}`);
      const finalGrid = await session.capturePaneGrid();
      expect(findFooter(finalGrid), finalGrid.join("\n")).not.toBeNull();

      await session.kill();
      session = null;
    },
    TIMEOUT,
  );

  test(
    "idle theme monitoring stays silent and notifications retint the transcript once",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-theme-reset-replay-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "theme-reset.fxtape");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(stderrPath, "");

      const inlineMarker = "THEME_RESET_INLINE_CODE";
      const inlineTailMarker = "THEME_RESET_INLINE_TAIL";
      const gateway = startFakeGateway([
        fakeGatewayFinalText(
          `THEME_RESET_FIRST_RESPONSE \`${inlineMarker} ${"x".repeat(10_000)}\` ${inlineTailMarker}\n`,
        ),
        fakeGatewayFinalText("THEME_RESET_SECOND_RESPONSE"),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-theme-reset-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_RECORD: tapePath,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "theme,frame_schedule,frame_commit,resize",
        },
        stderrPath,
        width: 120,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await new Promise((resolve) => setTimeout(resolve, 200));
      const initialInputRows = (await session.capturePaneGrid()).filter(isInputRow);
      expect(initialInputRows).toEqual(["┃"]);
      await session.sendText("Record a theme reset transcript marker.");
      await session.waitForText(inlineTailMarker, TIMEOUT);

      const resetCountBefore = countOccurrences(
        Buffer.concat((await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload)).toString(),
        "\x1b[3J",
      );
      let trace = readFileSync(tracePath, "utf8");
      let fenceRequests = countOccurrences(trace, "theme_query_requested kind=response_fence");
      let backgroundRequests = countOccurrences(trace, "theme_query_requested kind=background");
      const stdoutBeforeIdle = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString();
      const rawFenceRequests = countOccurrences(stdoutBeforeIdle, "\x1b[c");
      const rawBackgroundRequests = countOccurrences(
        stdoutBeforeIdle,
        "\x1b]11;?\x1b\\",
      );

      await new Promise((resolve) => setTimeout(resolve, 1_300));
      trace = readFileSync(tracePath, "utf8");
      expect(countOccurrences(trace, "theme_query_requested kind=response_fence")).toBe(
        fenceRequests,
      );
      expect(countOccurrences(trace, "theme_query_requested kind=background")).toBe(
        backgroundRequests,
      );
      const stdoutAfterIdle = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString();
      expect(countOccurrences(stdoutAfterIdle, "\x1b[c")).toBe(rawFenceRequests);
      expect(countOccurrences(stdoutAfterIdle, "\x1b]11;?\x1b\\")).toBe(
        rawBackgroundRequests,
      );

      // tmux answers fx's background query from the pane's style, as a real
      // terminal reports its own colors.
      setPaneBackground(session, "#ffffff");
      sendRawTmuxBytes(
        session,
        "initial-theme-notification",
        Buffer.from("\x1b[?997;2n"),
      );
      await waitForTraceCount(
        tracePath,
        "theme_query_requested kind=response_fence",
        fenceRequests + 1,
      );
      await waitForTraceCount(
        tracePath,
        "theme_query_requested kind=background",
        backgroundRequests + 1,
      );
      await waitForTraceText(tracePath, "theme_update_settled light=true rgb=terminal");
      // The redraw in the new theme clears the screen, and the trace says so.
      await waitForTraceText(tracePath, "event=theme_change_redraw dropped=terminal_screen_and_scrollback");
      await waitForTapeOutputCount(tapePath, "\x1b[3J", resetCountBefore + 1);

      const replayed = await session.waitForText(inlineTailMarker, TIMEOUT);
      expect(replayed).not.toContain("?997");
      expect(replayed).not.toContain("rgb:ffff");
      expect((await session.capturePaneGrid()).join("\n")).not.toContain("rgb:ffff");
      const stdoutAfterLightTheme = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString();
      const lightReplayStart = stdoutAfterLightTheme.lastIndexOf("\x1b[3J");
      expect(lightReplayStart).toBeGreaterThanOrEqual(0);
      const lightReplayAndTail = stdoutAfterLightTheme.slice(lightReplayStart);
      // A builtin slot can draw its color with leading zeros, so that each
      // slot has bytes of its own.
      expect(lightReplayAndTail).toMatch(new RegExp(`\x1b\\[38;5;0*235m${inlineMarker}`));
      expect(lightReplayAndTail).not.toMatch(new RegExp(`\x1b\\[38;5;0*255m${inlineMarker}`));
      const resetCountAfter = countOccurrences(
        Buffer.concat((await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload)).toString(),
        "\x1b[3J",
      );
      expect(resetCountAfter).toBe(resetCountBefore + 1);
      expect(
        countOccurrences(
          await session.captureFullScrollback(),
          "THEME_RESET_FIRST_RESPONSE",
        ),
      ).toBe(1);

      trace = readFileSync(tracePath, "utf8");
      fenceRequests = countOccurrences(trace, "theme_query_requested kind=response_fence");
      backgroundRequests = countOccurrences(trace, "theme_query_requested kind=background");
      // The notification says light, but the terminal's dark background wins.
      setPaneBackground(session, "#000000");
      sendRawTmuxBytes(
        session,
        "theme-notification",
        Buffer.from("\x1b[?997;2n"),
      );
      const queryTrace = await waitForTraceCount(
        tracePath,
        "theme_query_requested kind=background",
        backgroundRequests + 1,
      );
      expect(
        countOccurrences(queryTrace, "theme_query_requested kind=response_fence"),
      ).toBeGreaterThanOrEqual(fenceRequests + 1);
      await waitForTraceText(tracePath, "theme_update_settled light=false rgb=terminal");
      expect(
        await waitForTapeOutputCount(tapePath, "\x1b[3J", resetCountBefore + 2),
      ).toBe(resetCountBefore + 2);

      await session.sendText("Confirm input survives the theme reset.");
      await session.waitForText("THEME_RESET_SECOND_RESPONSE", TIMEOUT);
      expect(session.isPaneAlive()).toBe(true);
      trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain("rgb=fallback");
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "a right-aligned table cell cut at a run of spaces stays flush right after a resize",
    async () => {
      const gateway = startFakeGateway([
        fakeGatewayFinalText(
          "| Name | Value |\n" +
            "|:-----|------:|\n" +
            "| one | aaaa  bbbb cccc dddd |\n" +
            "| two | short |\n\n" +
            "TABLE_RIGHT_TAIL\n",
        ),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        env: {
          AI_GATEWAY_API_KEY: "fake-table-right-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 80,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show the right-aligned table.");
      await session.waitForText("TABLE_RIGHT_TAIL", TIMEOUT);

      // At 18 columns the Value column holds 5 cells, and the cut of "aaaa
      // bbbb ..." falls in its run of 2 spaces. The kept line ends at "aaaa",
      // so it sits flush right like the cell's other lines.
      await session.resizeWindow(18, 40);
      await session.waitForPane(
        (pane) => pane.split("\n").some((row) => row.startsWith("  │ one")) && pane.includes("dddd"),
        TIMEOUT,
      );
      const rows = (await session.capturePaneGrid()).map((row) => row.trimEnd());
      const first = rows.findIndex((row) => row.startsWith("  │ one"));
      expect(rows.slice(first, first + 4)).toEqual([
        "  │ one  │  aaaa │",
        "  │      │  bbbb │",
        "  │      │  cccc │",
        "  │      │  dddd │",
      ]);
    },
    TIMEOUT,
  );

  test(
    "a reply row that wraps where a code span or a link ends in a run of spaces starts at its next word",
    async () => {
      // At 40 columns a reply row holds 38: the span ends with "zetaxxx",
      // and its last space, inside it, does not fit. The span's end sits
      // between that space and the next.
      const gateway = startFakeGateway([
        fakeGatewayFinalText(
          "`alpha beta gamma delta epsilon zetaxxx ` omega\n\n" +
            "[alpha beta gamma delta epsilon zetaxxx ](https://example.com) linknext\n\n" +
            "SPAN_SPACE_TAIL\n",
        ),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        env: {
          AI_GATEWAY_API_KEY: "fake-span-space-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 40,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show the spans.");
      await session.waitForText("SPAN_SPACE_TAIL", TIMEOUT);
      const rows = (await session.capturePaneGrid()).map((row) => row.trimEnd());
      const span = rows.indexOf("  alpha beta gamma delta epsilon zetaxxx");
      expect(span).toBeGreaterThanOrEqual(0);
      expect(rows[span + 1]).toBe("  omega");
      const link = rows.indexOf("  alpha beta gamma delta epsilon zetaxxx", span + 1);
      expect(link).toBeGreaterThan(span);
      expect(rows[link + 1]).toBe("  linknext");
    },
    TIMEOUT,
  );

  test(
    "a custom theme flip recolors inline code and links in prose, table cells, and a hidden agent",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-custom-theme-flip-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "custom-theme-flip.fxtape");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx", "themes"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      // A theme pair named like the files editors ship: fx follows the
      // terminal from one variant to its sibling.
      writeFileSync(
        join(home, ".fx", "themes", "probe-dark.json"),
        JSON.stringify({ type: "dark", name: "probe-dark", colors: { inline_code: "#88C0D0", link: "#81A1C1" } }),
      );
      writeFileSync(
        join(home, ".fx", "themes", "probe-light.json"),
        JSON.stringify({ type: "light", name: "probe-light", colors: { inline_code: "#176C74", link: "#0064B0" } }),
      );
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ theme: "probe-dark" }));
      writeFileSync(stderrPath, "");
      const dark = { code: "\x1b[38;2;136;192;208m", link: "\x1b[38;2;129;161;193m" };
      const light = { code: "\x1b[38;2;23;108;116m", link: "\x1b[38;2;0;100;176m" };

      const gateway = startFakeGateway([
        fakeGatewayFinalText(
          "Prose has `PROSE_CODE` and [PROSE_LINK](https://example.com/prose).\n\n" +
            "| Command | Docs |\n" +
            "|---------|------|\n" +
            "| `TABLE_CODE` | [TABLE_LINK](https://example.com/table) |\n\n" +
            "CUSTOM_THEME_TAIL\n",
        ),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-custom-theme-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          COLORTERM: "truecolor",
          FX_RECORD: tapePath,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "theme",
        },
        stderrPath,
        width: 120,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show prose and a table with code and links.");
      await session.waitForText("CUSTOM_THEME_TAIL", TIMEOUT);

      // The text before the last full redraw is the screen fx drew last.
      const lastRedraw = async (): Promise<string> => {
        const stdout = Buffer.concat((await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload)).toString();
        return stdout.slice(stdout.lastIndexOf("\x1b[3J"));
      };
      const expectColors = (drawn: string, want: typeof dark, other: typeof dark): void => {
        for (const marker of ["PROSE_CODE", "TABLE_CODE"]) {
          expect(drawn).toContain(`${want.code}${marker}`);
        }
        for (const marker of ["PROSE_LINK", "TABLE_LINK"]) {
          expect(drawn).toMatch(new RegExp(`${want.link.replace(/[[\]]/g, "\\$&")}(?:\\x1b\\[[0-9;]*m|\\x1b\\]8;[^\\x1b\\x07]*(?:\\x1b\\\\|\\x07))*${marker}`));
        }
        expect(drawn).not.toContain(other.code);
        expect(drawn).not.toContain(other.link);
      };
      const resets = async (): Promise<number> =>
        countOccurrences(Buffer.concat((await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload)).toString(), "\x1b[3J");

      // A second instance takes the screen, so the first one's transcript is
      // hidden when the terminal turns light.
      await session.sendText("/launch");
      await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      let resetsBefore = await resets();
      setPaneBackground(session, "#ffffff");
      sendRawTmuxBytes(session, "custom-theme-to-light", Buffer.from("\x1b[?997;2n"));
      await waitForTraceText(tracePath, "theme_update_settled light=true");
      await waitForTapeOutputCount(tapePath, "\x1b[3J", resetsBefore + 1);

      // Back on the first instance, its transcript shows the light colors.
      resetsBefore = await resets();
      await session.sendKeys("C-x");
      await session.waitForText("enter switch", TIMEOUT);
      await session.sendKeys("Up");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("fx 1/2") && !pane.includes("enter switch"), TIMEOUT);
      await waitForTapeOutputCount(tapePath, "\x1b[3J", resetsBefore + 1);
      await session.waitForText("CUSTOM_THEME_TAIL", TIMEOUT);
      expectColors(await lastRedraw(), light, dark);

      // And with it on screen, the flip back to dark recolors it again.
      resetsBefore = await resets();
      setPaneBackground(session, "#000000");
      sendRawTmuxBytes(session, "custom-theme-to-dark", Buffer.from("\x1b[?997;1n"));
      await waitForTraceText(tracePath, "theme_update_settled light=false");
      await waitForTapeOutputCount(tapePath, "\x1b[3J", resetsBefore + 1);
      await session.waitForText("CUSTOM_THEME_TAIL", TIMEOUT);
      expectColors(await lastRedraw(), dark, light);

      expect(session.isPaneAlive()).toBe(true);
      expect(readFileSync(tracePath, "utf8")).toContain("theme_variant_swapped from=probe-dark to=probe-light");
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "a /theme switch recolors every cell of a wrapped inline code span and link, backgrounds included",
    async () => {
      // A theme's inline code and link backgrounds on
      // wrapped rows, before and after a live /theme switch.
      const root = mkdtempSync(join(tmpdir(), "fx-wrapped-background-switch-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx", "themes"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "themes", "probe-bg-one.json"),
        JSON.stringify({
          type: "dark",
          name: "probe-bg-one",
          colors: { inline_code: { fg: "#ff0000", bg: "#112233" }, link: { fg: "#ff8800", bg: "#223344" } },
        }),
      );
      writeFileSync(
        join(home, ".fx", "themes", "probe-bg-two.json"),
        JSON.stringify({
          type: "dark",
          name: "probe-bg-two",
          colors: { inline_code: { fg: "#00ff00", bg: "#224466" }, link: { fg: "#00aaff", bg: "#443322" } },
        }),
      );
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ theme: "probe-bg-one" }));
      writeFileSync(stderrPath, "");
      const one = { code: { fg: "2;255;0;0", bg: "2;17;34;51", bold: false }, link: { fg: "2;255;136;0", bg: "2;34;51;68", bold: false } };
      const two = { code: { fg: "2;0;255;0", bg: "2;34;68;102", bold: false }, link: { fg: "2;0;170;255", bg: "2;68;51;34", bold: false } };

      const gateway = startFakeGateway([
        fakeGatewayFinalText(`See \`${numberedWords("CODE", 30)}\` and [${numberedWords("LINK", 20)}](https://example.com/paced) WRAPPED_BG_TAIL\n`),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-wrapped-background-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        stderrPath,
        width: 32,
        height: 50,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show a long code span and a long link.");
      await session.waitForReplyAndTurnEnd("WRAPPED_BG_TAIL", TIMEOUT);
      const before = await session.capturePaneEscapes();
      expectWordCells(before, "CODE", 30, one.code);
      expectWordCells(before, "LINK", 20, one.link);

      await session.sendText("/theme probe-bg-two");
      await session.waitForText("theme: probe-bg-two", TIMEOUT);
      const switched = await waitForStableEscapes(session, (escapes) => sameStyle(styleOfWord(escapes, "CODE01"), two.code));
      expectWordCells(switched, "CODE", 30, two.code);
      expectWordCells(switched, "LINK", 20, two.link);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    60_000,
  );

  test(
    "a /theme switch recolors the inline code and heading cells that later pacer ticks showed",
    async () => {
      // While a reply's finish is still on its way, the pacer shows a long
      // span over several ticks, and each later tick opens with a restore of
      // the span's style. A restore that wrote the slot's color and
      // background as escapes of their own would miss the transcript's
      // retint, keyed on each slot's whole escape, so after /theme the later
      // ticks' cells would keep the old colors.
      const root = mkdtempSync(join(tmpdir(), "fx-paced-theme-switch-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx", "themes"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const themes = [
        { name: "paced-one", code: { fg: "#ff0000", bg: "#112233" }, heading: { fg: "#ff0000", bold: true } },
        { name: "paced-two", code: { fg: "#00ff00", bg: "#224466" }, heading: { fg: "#0000ff", bold: true } },
        { name: "paced-three", code: { fg: "#ffff00", bg: "#664422" }, heading: { fg: "#00ffff", bold: true } },
      ];
      for (const theme of themes) {
        writeFileSync(
          join(home, ".fx", "themes", `${theme.name}.json`),
          JSON.stringify({ type: "dark", name: theme.name, colors: { inline_code: theme.code, heading: theme.heading } }),
        );
      }
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ theme: "paced-one" }));
      writeFileSync(stderrPath, "");
      const looks = {
        "paced-one": { code: { fg: "2;255;0;0", bg: "2;17;34;51", bold: false }, heading: { fg: "2;255;0;0", bg: "", bold: true } },
        "paced-two": { code: { fg: "2;0;255;0", bg: "2;34;68;102", bold: false }, heading: { fg: "2;0;0;255", bg: "", bold: true } },
        "paced-three": { code: { fg: "2;255;255;0", bg: "2;102;68;34", bold: false }, heading: { fg: "2;0;255;255", bg: "", bold: true } },
      };
      const expectLook = (escapes: string, name: keyof typeof looks): void => {
        expectWordCells(escapes, "HEAD", 30, looks[name].heading);
        expectWordCells(escapes, "CODE", 30, looks[name].code);
      };

      const held = heldFakeGatewayFinalText();
      const gateway = startFakeGateway([() => held.response]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-paced-theme-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
        },
        stderrPath,
        width: 60,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Stream a long heading and a long code span.");
      // One piece holds the heading and the span; the finish waits until the
      // pacer has shown the span's last word, so it shows the span over
      // several ticks instead of at once with the finish.
      held.send(`## ${numberedWords("HEAD", 30)}\n\n\`${numberedWords("CODE", 30)}\`\n\n`);
      await session.waitForText("CODE01", TIMEOUT);
      await session.waitForText("CODE30", TIMEOUT);
      held.release("PACED_DONE\n");
      await session.waitForReplyAndTurnEnd("PACED_DONE", TIMEOUT);
      expectLook(await session.capturePaneEscapes(), "paced-one");

      for (const name of ["paced-two", "paced-three"] as const) {
        await session.sendText(`/theme ${name}`);
        await session.waitForText(`theme: ${name}`, TIMEOUT);
        const switched = await waitForStableEscapes(session, (escapes) => sameStyle(styleOfWord(escapes, "CODE01"), looks[name].code));
        expectLook(switched, name);
      }
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    60_000,
  );

  test(
    "a /theme switch recolors a paced heading that shares a slot's color and a paced slot with only a background, also inside a heading",
    async () => {
      // A heading sharing inline code's or the link's
      // color, and an inline code slot with a background and bold but no color
      // (alone or inside a heading), must keep slot-mapped escapes that /theme
      // recolors across streamed chunks and a long wrapped styled span.
      const leadWords = numberedWords("LEAD", 6);
      const midWords = numberedWords("MID", 6);
      const longWords = numberedWords("PACE", 40);
      const cases = [
        {
          name: "heading-shares-inline-code",
          colors: [
            { inline_code: { fg: "#ff0000", bg: "#112233" }, heading: { fg: "#ff0000", bold: true } },
            { inline_code: { fg: "#00ff00", bg: "#224466" }, heading: { fg: "#0000ff", bold: true } },
            { inline_code: { fg: "#ffff00", bg: "#664422" }, heading: { fg: "#00ffff", bold: true } },
          ],
          chunks: [
            { text: `## *${leadWords}*\n\n`, waitFor: "LEAD06", notYet: "MID01" },
            { text: `## *${midWords}*\n\n`, waitFor: "MID06", notYet: "PACE01" },
            { text: `## *${longWords}*\n\n`, waitFor: "PACE40", notYet: null },
          ],
          looks: [
            { fg: "2;255;0;0", bg: "", bold: true },
            { fg: "2;0;0;255", bg: "", bold: true },
            { fg: "2;0;255;255", bg: "", bold: true },
          ],
        },
        {
          name: "heading-shares-link",
          colors: [
            { link: { fg: "#ff0000", bg: "#112233" }, heading: { fg: "#ff0000", bold: true } },
            { link: { fg: "#00ff00", bg: "#224466" }, heading: { fg: "#0000ff", bold: true } },
            { link: { fg: "#ffff00", bg: "#664422" }, heading: { fg: "#00ffff", bold: true } },
          ],
          chunks: [
            { text: `## *${leadWords}*\n\n`, waitFor: "LEAD06", notYet: "MID01" },
            { text: `## *${midWords}*\n\n`, waitFor: "MID06", notYet: "PACE01" },
            { text: `## *${longWords}*\n\n`, waitFor: "PACE40", notYet: null },
          ],
          looks: [
            { fg: "2;255;0;0", bg: "", bold: true },
            { fg: "2;0;0;255", bg: "", bold: true },
            { fg: "2;0;255;255", bg: "", bold: true },
          ],
        },
        {
          name: "background-only-inline-code",
          colors: [
            { inline_code: { bg: "#112233", bold: true } },
            { inline_code: { bg: "#224466", bold: true } },
            { inline_code: { bg: "#664422", bold: true } },
          ],
          chunks: [
            { text: `\`${leadWords}\`\n\n`, waitFor: "LEAD06", notYet: "MID01" },
            { text: `\`${midWords}\`\n\n`, waitFor: "MID06", notYet: "PACE01" },
            { text: `\`${longWords}\`\n\n`, waitFor: "PACE40", notYet: null },
          ],
          looks: [
            { fg: "", bg: "2;17;34;51", bold: true },
            { fg: "", bg: "2;34;68;102", bold: true },
            { fg: "", bg: "2;102;68;34", bold: true },
          ],
        },
        {
          name: "background-only-inline-code-inside-a-heading",
          colors: [
            { heading: { fg: "#ff0000", bold: true }, inline_code: { bg: "#112233", bold: true } },
            { heading: { fg: "#0000ff", bold: true }, inline_code: { bg: "#224466", bold: true } },
            { heading: { fg: "#00ffff", bold: true }, inline_code: { bg: "#664422", bold: true } },
          ],
          chunks: [
            { text: `## *Heading \`${leadWords}\`*\n\n`, waitFor: "LEAD06", notYet: "MID01" },
            { text: `## *Heading \`${midWords}\`*\n\n`, waitFor: "MID06", notYet: "PACE01" },
            { text: `## *Heading \`${longWords}\`*\n\n`, waitFor: "PACE40", notYet: null },
          ],
          looks: [
            { fg: "2;255;0;0", bg: "2;17;34;51", bold: true },
            { fg: "2;0;0;255", bg: "2;34;68;102", bold: true },
            { fg: "2;0;255;255", bg: "2;102;68;34", bold: true },
          ],
        },
      ];
      for (const paced of cases) {
        const root = mkdtempSync(join(tmpdir(), `fx-paced-slot-${paced.name}-`));
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const tracePath = join(root, "trace.log");
        tempDirs.push(root);
        mkdirSync(join(home, ".fx", "themes"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        paced.colors.forEach((colors, index) => {
          const name = `paced-${index + 1}`;
          writeFileSync(join(home, ".fx", "themes", `${name}.json`), JSON.stringify({ type: "dark", name, colors }));
        });
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ theme: "paced-1" }));
        writeFileSync(stderrPath, "");

        const held = heldFakeGatewayFinalText();
        const gateway = startFakeGateway([() => held.response]);
        gateways.push(gateway);
        session = await createResizeSession({
          cmd: shellQuote(FX_BIN),
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-paced-slot-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            COLORTERM: "truecolor",
            COLORFGBG: "15;0",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "pacer",
          },
          stderrPath,
          width: 60,
          height: 40,
        });
        const expectAllWords = (escapes: string, look: { fg: string; bg: string; bold: boolean }): void => {
          expectWordCells(escapes, "LEAD", 6, look);
          expectWordCells(escapes, "MID", 6, look);
          expectWordCells(escapes, "PACE", 40, look);
        };
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Stream a long styled span.");
        let visibleSteps = 0;
        for (const chunk of paced.chunks) {
          held.send(chunk.text);
          const pane = await session.waitForText(chunk.waitFor, TIMEOUT);
          expect(pane).toContain(chunk.waitFor);
          if (chunk.notYet) expect(pane).not.toContain(chunk.notYet);
          visibleSteps += 1;
        }
        expect(visibleSteps).toBe(3);
        held.release("PACED_SLOT_DONE\n");
        await session.waitForReplyAndTurnEnd("PACED_SLOT_DONE", TIMEOUT);
        expectAllWords(await session.capturePaneEscapes(), paced.looks[0]!);

        for (const index of [1, 2]) {
          const name = `paced-${index + 1}`;
          await session.sendText(`/theme ${name}`);
          await session.waitForText(`theme: ${name}`, TIMEOUT);
          const switched = await waitForStableEscapes(session, (escapes) => sameStyle(styleOfWord(escapes, "PACE01"), paced.looks[index]!));
          try {
            expectAllWords(switched, paced.looks[index]!);
          } catch (error) {
            throw new Error(`${paced.name} after /theme ${name}: ${(error as Error).message}`);
          }
        }
        // Each held semantic chunk painted visibly before the next chunk was
        // released, proving the styled reply streamed across distinct frames.
        // Because whole available segments now render on the next writable frame
        // rather than slicing styled blocks across timed word ticks, balanced
        // markdown chunks leave no open SGR across frames so restore_log_replayed
        // is not required here (pacer.zig unit tests and RestoreReplay.tla cover it).
        expect(countOccurrences(readFileSync(tracePath, "utf8"), "[pacer] reveal ")).toBeGreaterThanOrEqual(3);
        expect(session.isPaneAlive()).toBe(true);
        expectEmptyStderr(stderrPath);
        await session.kill();
        session = null;
      }
    },
    90_000,
  );

  test(
    "a paced quoted list keeps each item's marker and indent wherever a tick ends, also after a resize",
    async () => {
      // Streamed quoted list items must
      // keep each item's marker, indent, and combining-mark safety across
      // multiple revealed chunks and after a live resize, rather than falling
      // back to plain quote rows or leaving a bullet alone on its row. Chunks
      // are held two lines at a time until each chunk paints on screen.
      const root = mkdtempSync(join(tmpdir(), "fx-paced-quoted-list-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");

      const items = Array.from(
        { length: 16 },
        (_, index) => `> - item${String(index + 1).padStart(2, "0")} alpha beta gamma delta epsilon`,
      );
      const lines = [
        "> 12. [ ] task alpha beta gamma delta",
        ...items.slice(0, 8),
        "> - superlongwordthatwr more words here",
        ...items.slice(8),
        "> - \t\u0301abc def ghi jkl mno pqr stu",
      ];
      // Each row of the quote is an item's first row, with its marker, or a
      // row of its text under the item's text.
      const badItemRows = (grid: string[]): string[] => {
        const bad: string[] = [];
        let indent = -1;
        for (const row of grid) {
          if (!row.startsWith("  │ ")) continue;
          const body = row.slice("  │ ".length);
          if (body.startsWith("• ")) indent = "• ".length;
          else if (body.startsWith("12. ☐ ")) indent = "12. ☐ ".length;
          else if (indent < 0 || !body.startsWith(" ".repeat(indent)) || body[indent] === " ") bad.push(row);
        }
        return bad;
      };
      const expectItemRows = (grid: string[]): void => {
        expect(badItemRows(grid)).toEqual([]);
        expect(grid.filter((row) => row.startsWith("  │ • ")).length).toBe(18);
        expect(grid.filter((row) => row.startsWith("  │ 12. ☐ ")).length).toBe(1);
        expect(grid.join("\n")).not.toContain(" \u0301");
      };

      const held = heldFakeGatewayFinalText();
      const gateway = startFakeGateway([() => held.response]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-paced-quoted-list-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          COLORTERM: "truecolor",
          COLORFGBG: "15;0",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "pacer,resize",
        },
        stderrPath,
        width: 24,
        height: 70,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Stream a long quoted list.");
      const waitMarkers = [
        "item01",
        "item03",
        "item05",
        "item07",
        "more words",
        "item10",
        "item12",
        "item14",
        "item16",
        "stu",
      ];
      // Hold each two-line chunk until the previous chunk is visible on screen,
      // verifying distinct visible chunk progression without timers.
      let visibleChunks = 0;
      for (let chunkIndex = 0, index = 0; index < lines.length; chunkIndex += 1, index += 2) {
        held.send(lines.slice(index, index + 2).join("\n") + "\n");
        const pane = await session.waitForText(waitMarkers[chunkIndex]!, TIMEOUT);
        expect(pane).toContain(waitMarkers[chunkIndex]!);
        const nextMarker = waitMarkers[chunkIndex + 1];
        if (nextMarker) expect(pane).not.toContain(nextMarker);
        visibleChunks += 1;
      }
      expect(visibleChunks).toBe(waitMarkers.length);
      held.send("\n");
      await session.waitForText("stu", TIMEOUT);
      held.release("PACED_LIST_DONE\n");
      await session.waitForReplyAndTurnEnd("PACED_LIST_DONE", TIMEOUT);
      const dimMarkerLook: CellStyle = { fg: "", bg: "", bold: false, dim: true, italic: false };
      const plainTextLook: CellStyle = { fg: "", bg: "", bold: false, dim: false, italic: false };
      const expectMarkerStyles = (escapes: string): void => {
        let bullets = 0;
        let orderedTasks = 0;
        for (const row of styledRows(escapes)) {
          const text = row.map((cell) => cell.ch).join("");
          if (text.startsWith("  │ • ")) {
            bullets += 1;
            expect(sameStyle(row[2]!.style, dimMarkerLook)).toBe(true);
            expect(sameStyle(row[4]!.style, dimMarkerLook)).toBe(true);
            if (/^ {2}│ • (?:item\d\d|superlongwordthatwr)/.test(text)) {
              expect(sameStyle(row[6]!.style, plainTextLook)).toBe(true);
            }
          } else if (text.startsWith("  │ 12. ☐ ")) {
            orderedTasks += 1;
            expect(sameStyle(row[2]!.style, dimMarkerLook)).toBe(true);
            for (const col of [4, 5, 6, 8]) {
              expect(sameStyle(row[col]!.style, dimMarkerLook)).toBe(true);
            }
            expect(sameStyle(row[10]!.style, plainTextLook)).toBe(true);
          }
        }
        expect(bullets).toBe(18);
        expect(orderedTasks).toBe(1);
      };
      expectItemRows(await session.capturePaneGrid());
      expectMarkerStyles(await session.capturePaneEscapes());
      // Each held chunk arrived after the prior frame painted, proving the list
      // streamed across multiple distinct pacer frames. Showing whole available
      // segments on the next writable frame instead of timed word cuts leaves no
      // open SGR between balanced lines, so restore_log_replayed is not required
      // here (pacer.zig unit tests and RestoreReplay.tla cover mid-span restores).
      expect(countOccurrences(readFileSync(tracePath, "utf8"), "[pacer] reveal ")).toBeGreaterThanOrEqual(waitMarkers.length);

      await session.resizeWindow(30, 70, 500);
      await waitForTraceCount(tracePath, "settled_reset_committed", 1);
      await session.waitForText(/^ {2}│ • item01 alpha beta gamma$/m, TIMEOUT);
      expectItemRows(await session.capturePaneGrid());
      expectMarkerStyles(await session.capturePaneEscapes());
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    60_000,
  );

  test(
    "a paced reply keeps a bold italic theme's markers, and level-6 headings that start as markers stay prose, wherever a tick ends",
    async () => {
      // With a bold italic quote and list
      // marker theme, streamed list markers must keep their continuation indent
      // and level-6 headings starting with "│ ", "• ", or "☐ " after earlier
      // dim lines must stay prose, across held chunks and live resizes.
      const root = mkdtempSync(join(tmpdir(), "fx-paced-themed-markers-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx", "themes"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "themes", "probe-marks.json"),
        JSON.stringify({
          type: "dark",
          name: "probe-marks",
          colors: {
            quote: { fg: "#C86432", bg: "#0A141E", bold: true, italic: true },
            list_marker: { fg: "#64C832", bold: true, italic: true },
          },
        }),
      );
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ theme: "probe-marks" }));
      writeFileSync(stderrPath, "");

      const lines: string[] = [];
      for (let index = 1; index <= 8; index += 1) {
        const id = String(index).padStart(2, "0");
        lines.push(`> - item${id} alpha beta gamma delta epsilon`);
        lines.push(`> > - deep${id} alpha beta gamma delta`);
        lines.push(`${index + 9}. numbered${id} alpha beta gamma`);
        lines.push(`###### │ hrail${id} alpha beta gamma delta`);
        lines.push(`###### • hbull${id} alpha beta gamma delta`);
        lines.push(`###### ☐ hbox${id} alpha beta gamma delta`);
      }
      // Each item's rows after its first are under its text, and a
      // heading's second row, its last two words, starts as prose does.
      const badRows = (grid: string[]): string[] => {
        const bad: string[] = [];
        for (const [index, row] of grid.entries()) {
          const next = grid[index + 1] ?? "";
          if (/^ {2}│ • item\d\d /.test(row) && next !== "  │   delta epsilon") bad.push(`${row} / ${next}`);
          if (/^ {2}│ │ • deep\d\d /.test(row) && next !== "  │ │   gamma delta") bad.push(`${row} / ${next}`);
          if (/^ {3}\d\d\. numbered\d\d /.test(row) && next !== "       beta gamma") bad.push(`${row} / ${next}`);
          if (/^ {2}[│•☐] h(rail|bull|box)\d\d /.test(row) && next !== "  gamma delta") bad.push(`${row} / ${next}`);
        }
        return bad;
      };
      const expectRows = (grid: string[]): void => {
        expect(badRows(grid)).toEqual([]);
        expect(grid.filter((row) => /^ {2}│ • item\d\d /.test(row)).length).toBe(8);
        expect(grid.filter((row) => /^ {2}│ │ • deep\d\d /.test(row)).length).toBe(8);
        expect(grid.filter((row) => /^ {3}\d\d\. numbered\d\d /.test(row)).length).toBe(8);
        expect(grid.filter((row) => /^ {2}[│•☐] h(rail|bull|box)\d\d /.test(row)).length).toBe(24);
      };

      const held = heldFakeGatewayFinalText();
      const gateway = startFakeGateway([() => held.response]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-paced-themed-markers-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          COLORTERM: "truecolor",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "pacer,resize",
        },
        stderrPath,
        width: 30,
        height: 120,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Stream themed lists and headings.");
      // Hold each three-line chunk until the previous chunk is visible on
      // screen, verifying distinct visible chunk progression without timers.
      const chunkMarkers: string[] = [];
      for (let index = 0; index < lines.length; index += 3) {
        const groupId = String(Math.floor(index / 6) + 1).padStart(2, "0");
        chunkMarkers.push(index % 6 === 0 ? `numbered${groupId}` : `hbox${groupId}`);
      }
      for (let chunkIndex = 0, index = 0; index < lines.length; chunkIndex += 1, index += 3) {
        held.send(lines.slice(index, index + 3).join("\n") + "\n");
        const pane = await session.waitForText(chunkMarkers[chunkIndex]!, TIMEOUT);
        expect(pane).toContain(chunkMarkers[chunkIndex]!);
        const nextMarker = chunkMarkers[chunkIndex + 1];
        if (nextMarker) expect(pane).not.toContain(nextMarker);
      }
      held.send("\n");
      await session.waitForText("hbox08", TIMEOUT);
      held.release("PACED_THEMED_DONE\n");
      await session.waitForReplyAndTurnEnd("PACED_THEMED_DONE", TIMEOUT);
      const quoteLook: CellStyle = { fg: "2;200;100;50", bg: "2;10;20;30", bold: true, dim: false, italic: true };
      const listMarkerLook: CellStyle = { fg: "2;100;200;50", bg: "", bold: true, dim: false, italic: true };
      const plainBodyLook: CellStyle = { fg: "", bg: "", bold: false, dim: false, italic: false };
      const expectMarkerStyles = (escapes: string): void => {
        let quotedBullets = 0;
        let deepBullets = 0;
        let orderedItems = 0;
        let headingProse = 0;
        for (const row of styledRows(escapes)) {
          const text = row.map((cell) => cell.ch).join("");
          if (/^ {2}│ • item\d\d /.test(text)) {
            quotedBullets += 1;
            expect(sameStyle(row[2]!.style, quoteLook)).toBe(true);
            expect(sameStyle(row[4]!.style, listMarkerLook)).toBe(true);
            expect(sameStyle(row[6]!.style, plainBodyLook)).toBe(true);
          } else if (/^ {2}│ │ • deep\d\d /.test(text)) {
            deepBullets += 1;
            expect(sameStyle(row[2]!.style, quoteLook)).toBe(true);
            expect(sameStyle(row[4]!.style, quoteLook)).toBe(true);
            expect(sameStyle(row[6]!.style, listMarkerLook)).toBe(true);
            expect(sameStyle(row[8]!.style, plainBodyLook)).toBe(true);
          } else if (/^ {3}\d\d\. numbered\d\d /.test(text)) {
            orderedItems += 1;
            for (const col of [3, 4, 5]) {
              expect(sameStyle(row[col]!.style, listMarkerLook)).toBe(true);
            }
            expect(sameStyle(row[7]!.style, plainBodyLook)).toBe(true);
          } else if (/^ {2}[│•☐] h(rail|bull|box)\d\d /.test(text)) {
            headingProse += 1;
            expect(sameStyle(row[2]!.style, listMarkerLook)).toBe(false);
            expect(sameStyle(row[2]!.style, quoteLook)).toBe(false);
          }
        }
        expect(quotedBullets).toBe(8);
        expect(deepBullets).toBe(8);
        expect(orderedItems).toBe(8);
        expect(headingProse).toBe(24);
      };
      expectRows(await session.capturePaneGrid());
      expectMarkerStyles(await session.capturePaneEscapes());
      // Whole available segments render on the next writable frame instead of
      // timed word cuts, so balanced markdown lines leave no open SGR across
      // frames and restore_log_replayed is not required here (covered by
      // pacer.zig unit tests and RestoreReplay.tla).
      expect(countOccurrences(readFileSync(tracePath, "utf8"), "[pacer] reveal ")).toBeGreaterThanOrEqual(chunkMarkers.length);

      // The transcript keeps the streamed text, so resizes draw it again.
      await session.resizeWindow(31, 120, 500);
      await waitForTraceCount(tracePath, "settled_reset_committed", 1);
      await session.resizeWindow(30, 120, 500);
      await waitForTraceCount(tracePath, "settled_reset_committed", 2);
      await session.waitForText(/^ {2}│ • item01 alpha beta gamma$/m, TIMEOUT);
      expectRows(await session.capturePaneGrid());
      expectMarkerStyles(await session.capturePaneEscapes());
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    90_000,
  );

  test(
    "a quoted list item's link keeps no space before its close where the orphan rule drops a tab before a wide letter",
    async () => {
      // The orphan rule must not read the next row's first cell at the tab
      // its wrap drops as one column: under a prefix that leaves one column
      // it would find the wide letter after the tab too wide and give up, and
      // the plain wrap would leave the link's last space inside the link,
      // before its close.
      const root = mkdtempSync(join(tmpdir(), "fx-orphan-wide-after-tab-"));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      tempDirs.push(root);
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([
        fakeGatewayFinalText("> > > > - [\u4e16 bbbbbbb  \t](https://b.example)\u4e16\n\nOWDONE\n"),
      ]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: workspace,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-orphan-wide-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          COLORTERM: "truecolor",
        },
        stderrPath,
        width: 13,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Show a deep quoted link.");
      await session.waitForReplyAndTurnEnd("OWDONE", TIMEOUT);
      const escapes = await session.capturePaneEscapes();
      expect(escapes).toContain("https://b.example");
      const row = escapes.split("\n").find((line) => line.includes("bbbbbbb"));
      expect(row).toBeDefined();
      // The link closes right after its last letter on the row.
      expect(row!.slice(row!.indexOf("bbbbbbb") + "bbbbbbb".length)).toMatch(/^\x1b\]8;;\x1b\\/);
      expect(session.isPaneAlive()).toBe(true);
      expectEmptyStderr(stderrPath);
    },
    60_000,
  );

  test(
    "grow keeps the current composer at the wider terminal width",
    async () => {
      session = await launchAt(80, 30);
      await session.resizeWindow(120, 40);

      const grid = await session.capturePaneGrid();
      const footer = findFooter(grid);
      expect(footer).not.toBeNull();
      expect(session.paneSize()).toEqual({ cols: 120, rows: 40 });
      expect(grid[footer!.input]).toBe("┃");
    },
    TIMEOUT,
  );
});

// 52,429 x 5 is one cell past the 262,144 that fx's grids hold, and 4 x 65,535
// one row past the 65,534 they hold. tmux cannot make a pane either size, so
// these tests set the size of the pane's terminal itself.
const PAST_THE_CAP = [{ cols: 52_429, rows: 5 }, { cols: 4, rows: 65_535 }] as const;
const TOO_LARGE_SENTENCE =
  "fx needs a smaller terminal: at most 262144 cells, rows times columns, and at most 65534 rows or columns.\n";
const SET_TTY_SIZE =
  "import fcntl, os, struct, sys, termios; fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK); " +
  "fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', int(sys.argv[3]), int(sys.argv[2]), 0, 0)); os.close(fd)";

/** Sets the size of a terminal, and the kernel signals its foreground process group. */
function setTtySize(tty: string, cols: number, rows: number) {
  execFileSync("python3", ["-c", SET_TTY_SIZE, tty, String(cols), String(rows)]);
}

function paneTtyOf(active: TmuxSession): string {
  return active.run(["display-message", "-p", "-t", active.name, "#{pane_tty}"], { encoding: "utf8" }).trim();
}

function traceLength(path: string): number {
  return readFileSync(path, "utf8").length;
}

/** Waits, as the pane's own waits do, until the trace from `from` on matches `pattern`. */
async function waitForTraceAfter(active: TmuxSession, path: string, from: number, pattern: RegExp, label: string): Promise<void> {
  try {
    await active.waitForPane(() => pattern.test(readFileSync(path, "utf8").slice(from)), TIMEOUT);
  } catch (err) {
    throw new Error(`No ${label} in the trace:\n${readFileSync(path, "utf8").slice(from).slice(-4000)}\n${err}`);
  }
}

const COMMITTED_FRAME = /\[frame_schedule\] attempt_end outcome=committed/;
const HELD_FOR_SIZE = /\[resize\] invalid_dimensions err=TerminalTooLarge/;

function pastCapRoot(label: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-resize-${label}-`)));
  tempDirs.push(root);
  const home = join(root, "home");
  const tracePath = join(root, "trace.log");
  const stderrPath = join(root, "stderr.log");
  writeFileSync(tracePath, "");
  writeFileSync(stderrPath, "");
  return {
    home,
    tracePath,
    stderrPath,
    env: { HOME: home, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "app,resize,frame_schedule" },
    crashReport: () => existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl")),
  };
}

/** fx under an interactive shell, so Ctrl+Z stops it and `fg` continues it
 * with no resize signal, as a person's shell does. */
async function launchUnderJobControl(root: ReturnType<typeof pastCapRoot>): Promise<TmuxSession> {
  const active = await createResizeSession({
    cmd: "/bin/sh -i",
    env: { ...root.env, PS1: "RESIZE_SHELL> " },
    width: 120,
    height: 30,
    remainOnExit: true,
  });
  session = active;
  await active.waitForText("RESIZE_SHELL>", TIMEOUT);
  await active.sendText(`${shellQuote(FX_BIN)} 2>${shellQuote(root.stderrPath)}`);
  await active.waitForComposer(TIMEOUT);
  await active.sendLiteral("draft-across-stop");
  await active.waitForText("draft-across-stop", TIMEOUT);
  return active;
}

describe.skipIf(SKIP)("tui: a terminal larger than fx draws", () => {
  test(
    "a launch in a terminal larger than fx draws says what fits and ends as a launch that is too small does",
    async () => {
      for (const size of PAST_THE_CAP) {
        const root = pastCapRoot(`launch-${size.cols}x${size.rows}`);
        const launcher = `python3 -c ${shellQuote(SET_TTY_SIZE)} /dev/tty ${size.cols} ${size.rows} && exec ${shellQuote(FX_BIN)}`;
        const launch = await createResizeSession({
          cmd: `/bin/sh -c ${shellQuote(launcher)}`,
          env: root.env,
          stderrPath: root.stderrPath,
          remainOnExit: true,
        });
        session = launch;
        await launch.waitForPane(() => launch.paneStatus().dead, TIMEOUT);
        expect(paneExitMatches(launch.paneStatus(), 0)).toBe(true);
        expect(readFileSync(root.stderrPath, "utf8")).toBe(TOO_LARGE_SENTENCE);
        expect(root.crashReport()).toBe(false);
        await launch.kill();
        session = null;
      }
    },
    TIMEOUT * 2,
  );

  test(
    "a live resize past what fx draws holds frames, and fx paints again once the terminal fits",
    async () => {
      const root = pastCapRoot("live-past-cap");
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        env: root.env,
        stderrPath: root.stderrPath,
        width: 120,
        height: 30,
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      await active.sendLiteral("kept-across-resize");
      await active.waitForText("kept-across-resize", TIMEOUT);
      const tty = paneTtyOf(active);

      const heldFrom = traceLength(root.tracePath);
      for (const size of PAST_THE_CAP) {
        const at = traceLength(root.tracePath);
        setTtySize(tty, size.cols, size.rows);
        await waitForTraceAfter(active, root.tracePath, at, HELD_FOR_SIZE, `the hold at ${size.cols}x${size.rows}`);
      }
      const fits = traceLength(root.tracePath);
      expect(readFileSync(root.tracePath, "utf8").slice(heldFrom, fits)).not.toMatch(COMMITTED_FRAME);
      expect(active.isAlive()).toBe(true);

      setTtySize(tty, 120, 30);
      await waitForTraceAfter(active, root.tracePath, fits, /\[resize\] settled_reset_committed/, "the reset of the size that fits");
      await waitForTraceAfter(active, root.tracePath, fits, COMMITTED_FRAME, "a frame at the size that fits");
      const grid = await active.capturePaneGrid();
      expect(findFooterBlocks(grid)).toHaveLength(1);
      expect(grid.join("\n")).toContain("kept-across-resize");
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      expect(root.crashReport()).toBe(false);
    },
    TIMEOUT * 3,
  );

  test(
    "fx continued after Ctrl+Z in a terminal that grew past what it draws holds frames until the terminal fits",
    async () => {
      const root = pastCapRoot("resume-past-cap");
      const active = await launchUnderJobControl(root);
      const tty = paneTtyOf(active);
      await active.sendKeys("C-z");
      await active.waitForPane((pane) => /stopped|suspended/i.test(pane), TIMEOUT);
      // The shell holds the terminal now, so the resize signal goes to it.
      setTtySize(tty, 4, 65_535);
      const resumed = traceLength(root.tracePath);
      await active.sendText("fg");
      await waitForTraceAfter(active, root.tracePath, resumed, /event=job_control_resume_redraw/, "the resume");
      await waitForTraceAfter(active, root.tracePath, resumed, HELD_FOR_SIZE, "the hold after the resume");
      const fits = traceLength(root.tracePath);
      expect(readFileSync(root.tracePath, "utf8").slice(resumed, fits)).not.toMatch(COMMITTED_FRAME);

      setTtySize(tty, 120, 30);
      await waitForTraceAfter(active, root.tracePath, fits, COMMITTED_FRAME, "a frame at the size that fits");
      await active.waitForText("draft-across-stop", TIMEOUT);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      expect(root.crashReport()).toBe(false);
    },
    TIMEOUT * 3,
  );

  test(
    "fx stopped while it held frames paints again when it continues in a terminal that fits",
    async () => {
      const root = pastCapRoot("resume-fits");
      const active = await launchUnderJobControl(root);
      const tty = paneTtyOf(active);
      const grown = traceLength(root.tracePath);
      setTtySize(tty, 4, 65_535);
      await waitForTraceAfter(active, root.tracePath, grown, HELD_FOR_SIZE, "the hold at 4x65535");
      await active.sendKeys("C-z");
      await active.waitForPane((pane) => /stopped|suspended/i.test(pane), TIMEOUT);
      // The terminal fits again while fx is stopped, and fx gets no signal of it.
      setTtySize(tty, 120, 30);
      const resumed = traceLength(root.tracePath);
      await active.sendText("fg");
      await waitForTraceAfter(active, root.tracePath, resumed, COMMITTED_FRAME, "a frame after the resume");
      await active.waitForText("draft-across-stop", TIMEOUT);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      expect(root.crashReport()).toBe(false);
    },
    TIMEOUT * 3,
  );

  // A tape of a session resized while fx was stopped must not replay the
  // frames after `fg` at the old size.
  test(
    "fx continued after Ctrl+Z in a terminal resized while it was stopped records the new size on its tape",
    async () => {
      const base = pastCapRoot("resume-tape");
      const tapePath = join(dirname(base.tracePath), "resume.fxtape");
      const root = { ...base, env: { ...base.env, FX_RECORD: tapePath } };
      const active = await launchUnderJobControl(root);
      const tty = paneTtyOf(active);
      await active.sendKeys("C-z");
      await active.waitForPane((pane) => /stopped|suspended/i.test(pane), TIMEOUT);
      setTtySize(tty, 100, 40);
      const resumed = traceLength(root.tracePath);
      await active.sendText("fg");
      await waitForTraceAfter(active, root.tracePath, resumed, COMMITTED_FRAME, "a frame after the resume");
      const sizes = (await readWholeTape(tapePath, TIMEOUT))
        .filter((frame) => frame.kind === 3)
        .map((frame) => [frame.payload.readUInt16LE(0), frame.payload.readUInt16LE(2)]);
      expect(sizes.at(-1)).toEqual([100, 40]);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
      expect(root.crashReport()).toBe(false);
    },
    TIMEOUT * 3,
  );
});

describe.skipIf(SKIP)("tui: rows above a short terminal's first view", () => {
  // The scrollback's rows, trimmed and joined with spaces, so text that a
  // short pane wraps reads whole.
  function joinedRows(scrollback: string): string {
    return scrollback
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.length > 0)
      .join(" ");
  }

  function count(text: string, needle: string): number {
    return text.split(needle).length - 1;
  }

  async function waitForJoinedCount(
    s: TmuxSession,
    needle: string,
    want: number,
    timeoutMs = TIMEOUT,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let joined = "";
    while (Date.now() < deadline) {
      joined = joinedRows(await s.captureFullScrollback());
      if (count(joined, needle) >= want) return joined;
      await Bun.sleep(100);
    }
    throw new Error(`Timed out waiting for ${want} of ${needle}\n${await s.captureFullScrollback()}`);
  }

  function shortTerminalEnv(gateway: ReturnType<typeof startFakeGateway>) {
    return {
      AI_GATEWAY_API_KEY: "fake-short-terminal-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      NO_COLOR: "1",
    };
  }

  /// fx started with an unknown FX_THEME on a `width`x`height` pane, then a
  /// twenty-row reply: the full scrollback holds the banner, the theme
  /// notice, and every reply row once.
  async function expectUnknownThemeStartKeepsEveryRow(width: number, height: number) {
    const rows = Array.from({ length: 20 }, (_, i) => `reply-row-${String(i + 1).padStart(2, "0")}`);
    const gateway = startFakeGateway([fakeGatewayFinalText(rows.join("\n\n"))]);
    gateways.push(gateway);
    session = await createResizeSession({
      cmd: shellQuote(FX_BIN),
      env: { ...shortTerminalEnv(gateway), FX_THEME: "nope" },
      width,
      height,
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Reply with twenty rows.");
    await waitForJoinedCount(session, rows[rows.length - 1]!, 1);
    await session.waitForComposer(TIMEOUT);
    const joined = joinedRows(await session.captureFullScrollback());
    expect(count(joined, "Run /help for commands")).toBe(1);
    expect(count(
      joined,
      "FX_THEME names nope, which this fx doesn't have, so fx uses its own colors · unset FX_THEME, or set it to a theme /theme lists",
    )).toBe(1);
    for (const row of rows) expect(count(joined, row)).toBe(1);
  }

  test(
    "a start on a 60x5 pane with an unknown FX_THEME keeps the banner, the whole notice, and every reply row once",
    async () => {
      // The banner and the notice are taller than the 1-row transcript area
      // at the first frame, so its view starts below them; they are owed and
      // written later, never counted as in scrollback unwritten.
      await expectUnknownThemeStartKeepsEveryRow(60, 5);
    },
    TIMEOUT * 3,
  );

  test(
    "a start on a 40x7 pane with an unknown FX_THEME keeps the banner, the whole notice, and every reply row once",
    async () => {
      // The first frame pins the banner above the notice's last row, rows
      // that do not follow each other; the next frame must not write that row
      // into scrollback in place of the notice's first row.
      await expectUnknownThemeStartKeepsEveryRow(40, 7);
    },
    TIMEOUT * 3,
  );

  test(
    "/new on a 30x5 pane keeps the old session's rows and writes the new session's banner once",
    async () => {
      // `/new` scrolls the old rows into scrollback and clears the
      // transcript, so the new flow starts unwritten: its first view starts
      // below the banner rows that a 1-row area cannot hold, and those are
      // owed, not counted as in scrollback.
      const gateway = startFakeGateway([fakeGatewayFinalText("old-session-reply")]);
      gateways.push(gateway);
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        env: shortTerminalEnv(gateway),
        width: 30,
        height: 5,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Say something short.");
      await waitForJoinedCount(session, "old-session-reply", 1);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/new");
      const joined = await waitForJoinedCount(session, "/help", 2);
      await session.waitForComposer(TIMEOUT);
      const settled = joinedRows(await session.captureFullScrollback());
      expect(count(settled, "/help")).toBe(2);
      expect(count(settled, "old-session-reply")).toBe(1);
      expect(count(joined, "/help")).toBe(2);
    },
    TIMEOUT * 3,
  );
});

describe.skipIf(SKIP)("tui: a prompt sent at a short or narrow pane", () => {
  // The scrollback's rows, trimmed and joined with spaces, so text that a
  // narrow pane wraps reads whole.
  function joinedRows(scrollback: string): string {
    return scrollback
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.length > 0)
      .join(" ");
  }

  /** fx at 40x8 with a fake Gateway, shrunk to 25x4. */
  async function launchThenShrink(label: string, respond: () => Response | Promise<Response>) {
    const root = pastCapRoot(label);
    const gateway = startFakeGateway([respond]);
    gateways.push(gateway);
    session = await createResizeSession({
      cmd: shellQuote(FX_BIN),
      env: {
        ...root.env,
        AI_GATEWAY_API_KEY: "fake-small-pane-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        NO_COLOR: "1",
        FX_TRACE_SCOPES: "input,resize,worker",
      },
      stderrPath: root.stderrPath,
      width: 40,
      height: 8,
    });
    const active = session;
    await active.waitForComposer(TIMEOUT);
    const at = traceLength(root.tracePath);
    await active.resizeWindow(25, 4, 0);
    await waitForTraceAfter(active, root.tracePath, at, /\[resize\] settled_reset_committed/, "the reset at 25x4");
    return { root, gateway, active };
  }

  test(
    "its turn starts at once, and the reply lands once after the pane grows",
    async () => {
      const reply = Array.from({ length: 4 }, (_, i) => `small-pane-reply-${i + 1}`);
      let requested = false;
      const { root, gateway, active } = await launchThenShrink("small-pane-prompt", () => {
        requested = true;
        return fakeGatewayFinalText(reply.join("\n\n"));
      });
      const sent = traceLength(root.tracePath);
      await active.sendText("small pane prompt");
      expect(await waitForCondition(() => requested, 2_000)).toBe(true);
      await waitForTraceAfter(active, root.tracePath, sent, /assistant_chunk_applied/, "the reply in the transcript");

      const grow = traceLength(root.tracePath);
      await active.resizeWindow(40, 8, 0);
      await waitForTraceAfter(active, root.tracePath, grow, /\[resize\] settled_reset_committed/, "the reset at the size that fits");
      const joined = joinedRows(await waitForLiveScrollbackText(active, reply.at(-1)!, TIMEOUT));
      for (const row of reply) expect(countOccurrences(joined, row)).toBe(1);
      expect(countOccurrences(joined, "small pane prompt")).toBe(1);
      expect(gateway.requestCount()).toBe(1);
      expect(readFileSync(root.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "Ctrl+C while the pane is short stops its turn",
    async () => {
      const held = heldFakeGatewayFinalText();
      let requested = false;
      const { root, active } = await launchThenShrink("small-pane-cancel", () => {
        requested = true;
        return held.response;
      });
      await active.sendText("small pane prompt to stop");
      expect(await waitForCondition(() => requested, 2_000)).toBe(true);
      await active.sendKeys("C-c");
      const grow = traceLength(root.tracePath);
      await active.resizeWindow(40, 8, 0);
      await waitForTraceAfter(active, root.tracePath, grow, /\[resize\] settled_reset_committed/, "the reset at the size that fits");
      // The stop's notice shows once the pane fits.
      await active.waitForText("Cancelled", TIMEOUT);
      held.dispose();
    },
    TIMEOUT * 3,
  );

  test(
    "launching at 1 to 4 rows shows the composer, sends a prompt, supports menus and Ctrl+O, and resize to 80x24 restores the full view",
    async () => {
      for (const rows of [1, 2, 3, 4] as const) {
        const root = pastCapRoot(`short-rows-${rows}`);
        let requested = false;
        const reply = `short-row-${rows}-reply`;
        const gateway = startFakeGateway([
          () => {
            requested = true;
            return fakeGatewayFinalText(reply);
          },
        ]);
        gateways.push(gateway);
        session = await createResizeSession({
          cmd: shellQuote(FX_BIN),
          env: {
            ...root.env,
            AI_GATEWAY_API_KEY: "fake-short-row-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
            FX_TRACE_SCOPES: "input,resize,worker",
          },
          stderrPath: root.stderrPath,
          width: 80,
          height: rows,
        });
        const active = session;
        await active.waitForComposer(TIMEOUT);
        expect(active.isAlive()).toBe(true);

        // Open, filter, and close a menu at 1 to 4 rows without crashing or losing the composer.
        await active.sendText("/help");
        await active.waitForPane((pane) => /^┃ *$/m.test(pane), TIMEOUT);
        await active.sendLiteralText("m");
        await active.waitForPane((pane) => pane.includes("┃ m"), TIMEOUT);
        const beforeCloseMenu = traceLength(root.tracePath);
        await active.sendKeys("Escape");
        await waitForTraceAfter(active, root.tracePath, beforeCloseMenu, /menu closed and its query cleared/, "help menu close");
        await active.waitForPane((pane) => /^┃ *$/m.test(pane), TIMEOUT);

        const prompt = `short row prompt ${rows}`;
        const sent = traceLength(root.tracePath);
        await active.sendText(prompt);
        expect(await waitForCondition(() => requested, 5_000)).toBe(true);
        await waitForTraceAfter(active, root.tracePath, sent, /assistant_chunk_applied/, "the reply in the transcript");

        // Open and close Ctrl+O at 1 to 4 rows.
        await active.sendKeys("C-o");
        await active.waitForText("esc close", TIMEOUT);
        await active.sendKeys("Escape");
        await active.waitForComposer(TIMEOUT);

        const grow = traceLength(root.tracePath);
        await active.resizeWindow(80, 24, 0);
        await waitForTraceAfter(active, root.tracePath, grow, /\[resize\] settled_reset_committed/, "the reset at 80x24");
        const joined = joinedRows(await waitForLiveScrollbackText(active, reply, TIMEOUT));
        expect(countOccurrences(joined, prompt)).toBe(1);
        expect(countOccurrences(joined, reply)).toBe(1);
        expect(findFooterBlocks(await active.capturePaneGrid())).toHaveLength(1);
        expect(gateway.requestCount()).toBe(1);
        expect(readFileSync(root.stderrPath, "utf8")).toBe("");
        expect(root.crashReport()).toBe(false);
        await active.kill();
        session = null;
      }
    },
    TIMEOUT * 5,
  );

  test(
    "at 1 or 2 columns Enter sends the prompt and resize restores the prompt and reply",
    async () => {
      for (const cols of [1, 2] as const) {
        const root = pastCapRoot(`narrow-cols-${cols}`);
        let requested = false;
        const reply = `narrow-col-${cols}-reply`;
        const gateway = startFakeGateway([
          () => {
            requested = true;
            return fakeGatewayFinalText(reply);
          },
        ]);
        gateways.push(gateway);
        session = await createResizeSession({
          cmd: shellQuote(FX_BIN),
          env: {
            ...root.env,
            AI_GATEWAY_API_KEY: "fake-narrow-col-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            NO_COLOR: "1",
            FX_TRACE_SCOPES: "input,resize,worker",
          },
          stderrPath: root.stderrPath,
          width: cols,
          height: 24,
        });
        const active = session;
        await active.waitForComposer(TIMEOUT);
        const prompt = `narrow prompt ${cols}`;
        const sent = traceLength(root.tracePath);
        await active.sendText(prompt);
        expect(await waitForCondition(() => requested, 5_000)).toBe(true);
        await waitForTraceAfter(active, root.tracePath, sent, /assistant_chunk_applied/, "the reply in the transcript");
        expect(active.isAlive()).toBe(true);

        const grow = traceLength(root.tracePath);
        await active.resizeWindow(80, 24, 0);
        await waitForTraceAfter(active, root.tracePath, grow, /\[resize\] settled_reset_committed/, "the reset at 80x24");
        const joined = joinedRows(await waitForLiveScrollbackText(active, reply, TIMEOUT));
        expect(countOccurrences(joined, prompt)).toBe(1);
        expect(countOccurrences(joined, reply)).toBe(1);
        expect(findFooterBlocks(await active.capturePaneGrid())).toHaveLength(1);
        expect(gateway.requestCount()).toBe(1);
        expect(readFileSync(root.stderrPath, "utf8")).toBe("");
        expect(root.crashReport()).toBe(false);
        await active.kill();
        session = null;
      }
    },
    TIMEOUT * 4,
  );
});

describe.skipIf(SKIP)("oversized table and code block preview freeze", () => {
  function extractOrderedMarkers(text: string, prefix: string): number[] {
    const re = new RegExp(`${prefix}(\\d{2})`, "g");
    const found: number[] = [];
    for (const m of text.matchAll(re)) found.push(Number(m[1]));
    return found;
  }

  function expectExactlyOnceInOrder(text: string, prefix: string, count: number): void {
    const found = extractOrderedMarkers(text, prefix);
    const expected = Array.from({ length: count }, (_, i) => i + 1);
    expect(found).toEqual(expected);
  }

  function extractBlockSegment(scrollback: string, startMarker: string, endMarker: string): string[] {
    const lines = scrollback.split("\n").map((line) => line.trimEnd());
    const startIdx = lines.findIndex((line) => line.includes(startMarker));
    const endIdx = lines.findIndex((line, idx) => idx > startIdx && line.includes(endMarker));
    expect(startIdx).toBeGreaterThanOrEqual(0);
    expect(endIdx).toBeGreaterThan(startIdx);
    return lines.slice(startIdx, endIdx + 1);
  }

  function buildBlockRows(kind: "table" | "code", prefix: string, start: number, end: number): string[] {
    const rows: string[] = [];
    for (let i = start; i <= end; i++) {
      const id = `${prefix}${String(i).padStart(2, "0")}`;
      rows.push(kind === "table" ? `| ${id} | ${i} |\n` : `const ${id} = ${i};\n`);
    }
    return rows;
  }

  function createGate(): { wait: () => Promise<void>; release: () => void } {
    let resolved = false;
    let resolveFn!: () => void;
    const promise = new Promise<void>((resolve) => {
      resolveFn = resolve;
    });
    return {
      wait: () => promise,
      release: () => {
        if (resolved) return;
        resolved = true;
        resolveFn();
      },
    };
  }

  function createHeldSseResponse(
    gates: Array<{ release: () => void }>,
    driver: (
      send: (event: object) => void,
      finish: () => void,
      isClosed: () => boolean,
    ) => Promise<void>,
  ): Response {
    const encoder = new TextEncoder();
    let closed = false;
    const stop = () => {
      closed = true;
      for (const gate of gates) gate.release();
    };
    return new Response(
      new ReadableStream<Uint8Array>({
        start(controller) {
          const send = (event: object) => {
            if (closed) return;
            try {
              controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
            } catch {
              stop();
            }
          };
          const finish = () => {
            if (closed) return;
            closed = true;
            try {
              controller.enqueue(encoder.encode("data: [DONE]\n\n"));
              controller.close();
            } catch {
              // Consumer cancelled or closed early.
            }
          };
          void driver(send, finish, () => closed)
            .catch(() => {
              stop();
            })
            .finally(() => {
              if (!closed) {
                closed = true;
                try {
                  controller.close();
                } catch {
                  // Already closed or cancelled.
                }
              }
            });
        },
        cancel() {
          stop();
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  }

  for (const size of [
    { cols: 80, rows: 24 },
    { cols: 155, rows: 79 },
  ] as const) {
    for (const kind of ["table", "code"] as const) {
      for (const delivery of ["individual", "burst"] as const) {
        test(
          `95-row ${kind} (${delivery}) freezes at overflow, keeps input responsive, and matches single delivery at ${size.cols}x${size.rows}`,
          async () => {
            const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tall-block-${kind}-${delivery}-${size.cols}x${size.rows}-`)));
            tempDirs.push(root);
            const home = join(root, "home");
            const workspace = join(root, "workspace");
            const tracePath = join(root, "trace.log");
            const stderrPath = join(root, "stderr.log");
            mkdirSync(join(home, ".fx"), { recursive: true });
            mkdirSync(workspace, { recursive: true });
            writeFileSync(join(home, ".fx", "settings.json"), "{}");
            writeFileSync(tracePath, "");
            writeFileSync(stderrPath, "");

            const prefix = kind === "table" ? "ETBL" : "ECOD";
            const opener = kind === "table"
              ? "Intro prose.\n\n| id | val |\n| --- | --- |\n"
              : "Intro prose.\n\n```zig\n";
            const closer = kind === "table" ? "\nBLOCK_DELIVERY_END\n" : "```\n\nBLOCK_DELIVERY_END\n";
            const allRows = buildBlockRows(kind, prefix, 1, 95).join("");

            const overflowGate = createGate();
            const moreOverflowGate = createGate();
            const closeGate = createGate();
            const gates = [overflowGate, moreOverflowGate, closeGate];

            const gateway = startDynamicFakeGateway((raw) => {
              if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Tall block title");
              if (raw.includes("SINGLE_DELIVERY_BASELINE")) {
                return fakeGatewayFinalText(`${opener}${allRows}${closer}`);
              }
              return createHeldSseResponse(gates, async (send, finish, isClosed) => {
                send({ type: "text-delta", id: "tall_1", delta: opener });
                const initial = buildBlockRows(kind, prefix, 1, 4);
                if (delivery === "individual") {
                  for (const row of initial) send({ type: "text-delta", id: "tall_1", delta: row });
                } else {
                  send({ type: "text-delta", id: "tall_1", delta: initial.join("") });
                }
                await overflowGate.wait();
                if (isClosed()) return;
                const overflow1 = buildBlockRows(kind, prefix, 5, 75);
                if (delivery === "individual") {
                  for (const row of overflow1) send({ type: "text-delta", id: "tall_1", delta: row });
                } else {
                  send({ type: "text-delta", id: "tall_1", delta: overflow1.join("") });
                }
                await moreOverflowGate.wait();
                if (isClosed()) return;
                const overflow2 = buildBlockRows(kind, prefix, 76, 85);
                if (delivery === "individual") {
                  for (const row of overflow2) send({ type: "text-delta", id: "tall_1", delta: row });
                } else {
                  send({ type: "text-delta", id: "tall_1", delta: overflow2.join("") });
                }
                await closeGate.wait();
                if (isClosed()) return;
                const tail = buildBlockRows(kind, prefix, 86, 95);
                if (delivery === "individual") {
                  for (const row of tail) send({ type: "text-delta", id: "tall_1", delta: row });
                } else {
                  send({ type: "text-delta", id: "tall_1", delta: tail.join("") });
                }
                send({ type: "text-delta", id: "tall_1", delta: closer });
                send({
                  type: "finish",
                  finishReason: { unified: "stop", raw: "stop" },
                  usage: { inputTokens: { total: 4 }, outputTokens: { total: 95 } },
                });
                finish();
              });
            });
            gateways.push(gateway);

            const launchSession = async (label: string) => {
              const subHome = join(root, `home-${label}`);
              mkdirSync(join(subHome, ".fx"), { recursive: true });
              writeFileSync(join(subHome, ".fx", "settings.json"), "{}");
              const s = await createResizeSession({
                cmd: shellQuote(FX_BIN),
                cwd: workspace,
                env: {
                  HOME: subHome,
                  AI_GATEWAY_API_KEY: "fake-tall-block-key",
                  VERCEL_OIDC_TOKEN: undefined,
                  FX_DISABLE_KEYCHAIN: "1",
                  FX_TEST_SKIP_ONBOARDING: "1",
                  FX_AUTO_UPGRADE: "0",
                  FX_MODEL: FAKE_GATEWAY_MODEL,
                  FX_PERMISSION_MODE: "ask",
                  FX_SOUND: "0",
                  FX_GATEWAY_BASE_URL: gateway.baseUrl,
                  FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                  FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
                  FX_TRACE_LOG: tracePath,
                  FX_TRACE_SCOPES: "transcript",
                  NO_COLOR: "1",
                },
                width: size.cols,
                height: size.rows,
                stderrPath,
              });
              await s.waitForComposer(TIMEOUT);
              return s;
            };

            let singleSession: TmuxSession | null = null;
            try {
              session = await launchSession("streamed");
              const active = session;
              await active.sendText("Stream the 95-row block.");

              // Hold blocks until closed: while open rows stream, nothing of the
              // block is drawn on screen, the footer shows live progress, and
              // typing into the composer stays responsive.
              const statusLabel = kind === "table" ? "Writing table" : "Writing code";
              await active.waitForText("Intro prose.", TIMEOUT);
              await active.waitForText(statusLabel, TIMEOUT);
              const phase1Pane = await active.capturePane();
              expect(phase1Pane).not.toContain(`${prefix}01`);
              expect(phase1Pane).not.toContain(`${prefix}04`);

              // Phase 2: send rows 5..75 and confirm block stays held with growing progress.
              overflowGate.release();
              const midProgress = kind === "table" ? "Writing table… 77 rows" : "Writing code… 75 lines";
              await active.waitForText(midProgress, TIMEOUT);
              const pausedFirst = await active.capturePane();
              expect(pausedFirst).not.toContain(`${prefix}01`);
              expect(pausedFirst).not.toContain(`${prefix}75`);

              // Send rows 76..85 while held and confirm composer input stays responsive.
              moreOverflowGate.release();
              const moreProgress = kind === "table" ? "Writing table… 87 rows" : "Writing code… 85 lines";
              await active.waitForText(moreProgress, TIMEOUT);
              await active.sendLiteral("draft-ok");
              await active.waitForText("draft-ok", TIMEOUT);
              const pausedSecond = await active.capturePane();
              expect(pausedSecond).not.toContain(`${prefix}01`);
              expect(pausedSecond).not.toContain(`${prefix}85`);
              await active.sendKeys("C-u");

              // Phase 3: release closure and verify full scrollback matches a separate single delivery.
              closeGate.release();
              await active.waitForReplyAndTurnEnd("BLOCK_DELIVERY_END", TIMEOUT);
              const streamedFull = await active.captureFullScrollback();
              expectExactlyOnceInOrder(streamedFull, prefix, 95);
              const streamedSegment = extractBlockSegment(streamedFull, "Intro prose.", "BLOCK_DELIVERY_END");

              // Separate clean single delivery at the same terminal dimensions.
              singleSession = await launchSession("single");
              await singleSession.sendText("SINGLE_DELIVERY_BASELINE");
              await singleSession.waitForReplyAndTurnEnd("BLOCK_DELIVERY_END", TIMEOUT);
              const singleFull = await singleSession.captureFullScrollback();
              expectExactlyOnceInOrder(singleFull, prefix, 95);
              const singleSegment = extractBlockSegment(singleFull, "Intro prose.", "BLOCK_DELIVERY_END");

              expect(streamedSegment).toEqual(singleSegment);
              expect(readFileSync(stderrPath, "utf8")).toBe("");
            } finally {
              for (const gate of gates) gate.release();
              if (singleSession) await singleSession.kill();
            }
          },
          TIMEOUT * 3,
        );
      }
    }
  }

  test(
    "first-update overflow preserves prior text, resize keeps paused block paused, and Esc cancel commits received rows once",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tall-block-edges-")));
      tempDirs.push(root);
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(tracePath, "");
      writeFileSync(stderrPath, "");

      const firstTooTallCloseGate = createGate();
      const t2OverflowGate = createGate();
      const resizeMoreGate = createGate();
      const resizeCloseGate = createGate();
      const t3OverflowGate = createGate();
      const t3CancelHold = createGate();
      const allGates = [
        firstTooTallCloseGate,
        t2OverflowGate,
        resizeMoreGate,
        resizeCloseGate,
        t3OverflowGate,
        t3CancelHold,
      ];

      let turn = 0;
      const gateway = startDynamicFakeGateway((raw) => {
        if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Edge cases title");
        turn += 1;
        if (turn === 1) {
          return createHeldSseResponse([firstTooTallCloseGate], async (send, finish, isClosed) => {
            send({ type: "text-delta", id: "t1", delta: "PRIOR_TEXT_KEPT\n\n" });
            const huge = "| id | v |\n| --- | --- |\n" + buildBlockRows("table", "FOBL", 1, 30).join("");
            send({ type: "text-delta", id: "t1", delta: huge });
            await firstTooTallCloseGate.wait();
            if (isClosed()) return;
            send({ type: "text-delta", id: "t1", delta: "\nTURN1_DONE\n" });
            send({
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 4 }, outputTokens: { total: 30 } },
            });
            finish();
          });
        }
        if (turn === 2) {
          return createHeldSseResponse([t2OverflowGate, resizeMoreGate, resizeCloseGate], async (send, finish, isClosed) => {
            send({
              type: "text-delta",
              id: "t2",
              delta: "Resize turn.\n\n```zig\n" + buildBlockRows("code", "RCOB", 1, 5).join(""),
            });
            await t2OverflowGate.wait();
            if (isClosed()) return;
            send({
              type: "text-delta",
              id: "t2",
              delta: buildBlockRows("code", "RCOB", 6, 30).join(""),
            });
            await resizeMoreGate.wait();
            if (isClosed()) return;
            send({
              type: "text-delta",
              id: "t2",
              delta: buildBlockRows("code", "RCOB", 31, 45).join(""),
            });
            await resizeCloseGate.wait();
            if (isClosed()) return;
            send({ type: "text-delta", id: "t2", delta: "```\n\nTURN2_AFTER_RESIZE\n" });
            send({
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 4 }, outputTokens: { total: 45 } },
            });
            finish();
          });
        }
        if (turn === 3) {
          return createHeldSseResponse([t3OverflowGate, t3CancelHold], async (send, _finish, isClosed) => {
            send({
              type: "text-delta",
              id: "t3",
              delta: "Cancel turn.\n\n```zig\n" + buildBlockRows("code", "CCOD", 1, 5).join(""),
            });
            await t3OverflowGate.wait();
            if (isClosed()) return;
            send({
              type: "text-delta",
              id: "t3",
              delta: buildBlockRows("code", "CCOD", 6, 35).join(""),
            });
            // Wait until cancelled or test teardown releases the hold.
            await t3CancelHold.wait();
          });
        }
        return fakeGatewayFinalText("TURN4_CLEAN");
      });
      gateways.push(gateway);

      try {
        session = await createResizeSession({
          cmd: shellQuote(FX_BIN),
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-tall-block-edge-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_PERMISSION_MODE: "ask",
            FX_SOUND: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "transcript,resize",
            NO_COLOR: "1",
          },
          width: 80,
          height: 24,
          stderrPath,
        });
        const active = session;
        await active.waitForComposer(TIMEOUT);

        // Turn 1 (hold blocks until closed): 30-row open table preserves prior prose and stays held until closed.
        await active.sendText("turn 1");
        await active.waitForText("PRIOR_TEXT_KEPT", TIMEOUT);
        await active.waitForText("Writing table… 32 rows", TIMEOUT);
        const t1Paused = await active.capturePane();
        expect(t1Paused).toContain("PRIOR_TEXT_KEPT");
        expect(t1Paused).not.toContain("FOBL01");
        expect(t1Paused).not.toContain("FOBL30");
        firstTooTallCloseGate.release();
        await active.waitForReplyAndTurnEnd("TURN1_DONE", TIMEOUT);
        expectExactlyOnceInOrder(await active.captureFullScrollback(), "FOBL", 30);

        // Turn 2 (hold blocks until closed): held code block stays held across resize 80x24 -> 155x79 and renders at final width.
        await active.sendText("turn 2");
        await active.waitForText("Writing code… 5 lines", TIMEOUT);
        t2OverflowGate.release();
        await active.waitForText("Writing code… 30 lines", TIMEOUT);
        const t2BeforeResize = await active.capturePane();
        expect(t2BeforeResize).not.toContain("RCOB05");
        expect(t2BeforeResize).not.toContain("RCOB30");

        await active.resizeWindow(155, 79, 0);
        resizeMoreGate.release();
        await active.waitForText("Writing code… 45 lines", TIMEOUT);
        const t2AfterResize = await active.capturePane();
        expect(t2AfterResize).not.toContain("RCOB05");
        expect(t2AfterResize).not.toContain("RCOB45");
        resizeCloseGate.release();
        await active.waitForReplyAndTurnEnd("TURN2_AFTER_RESIZE", TIMEOUT);
        expectExactlyOnceInOrder(await active.captureFullScrollback(), "RCOB", 45);

        // Turn 3 (hold blocks until closed): resize back to 80x24, cancel mid-held block via Esc Esc -> commits all 35 received lines once before Cancelled.
        await active.resizeWindow(80, 24, 0);
        await active.sendText("turn 3");
        await active.waitForText("Writing code… 5 lines", TIMEOUT);
        t3OverflowGate.release();
        await active.waitForText("Writing code… 35 lines", TIMEOUT);
        expect(await active.capturePane()).not.toContain("CCOD35");
        await active.sendInterruptEscapePair(TIMEOUT);
        await active.waitForText("Cancelled", TIMEOUT);
        await active.waitForStableComposer(TIMEOUT);
        t3CancelHold.release();
        expectExactlyOnceInOrder(await active.captureFullScrollback(), "CCOD", 35);

        // Turn 4: clean next turn, no stale updates.
        await active.sendText("turn 4");
        await active.waitForReplyAndTurnEnd("TURN4_CLEAN", TIMEOUT);
        expectExactlyOnceInOrder(await active.captureFullScrollback(), "CCOD", 35);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        for (const gate of allGates) gate.release();
      }
    },
    TIMEOUT * 4,
  );

  for (const kind of ["code", "table"] as const) {
    test(
      `95-row ${kind} (individual) shrinks 155x79 -> 80x24 at row 80 without blanking and matches single delivery`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tall-shrink-${kind}-`)));
        tempDirs.push(root);
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const tracePath = join(root, "trace.log");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), "{}");
        writeFileSync(tracePath, "");
        writeFileSync(stderrPath, "");

        const prefix = kind === "table" ? "KTB" : "KCD";
        const opener = kind === "table" ? "INTRO_LINE\n\n| id | val |\n| --- | --- |\n" : "INTRO_LINE\n\n```zig\n";
        const closer = kind === "table" ? "\nAFTER_PROSE done.\n" : "```\n\nAFTER_PROSE done.\n";
        const fullBlock = opener + buildBlockRows(kind, prefix, 1, 95).join("") + closer;

        const rowGates = Array.from({ length: 97 }, () => createGate());
        let reqCount = 0;
        const gateway = startDynamicFakeGateway((raw) => {
          if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Shrink title");
          reqCount += 1;
          if (reqCount === 2) return fakeGatewayFinalText(fullBlock);
          return createHeldSseResponse(rowGates, async (send, finish, isClosed) => {
            send({ type: "text-delta", id: "sh_1", delta: opener });
            await rowGates[0]!.wait();
            for (let i = 1; i <= 95; i++) {
              if (isClosed()) return;
              send({ type: "text-delta", id: "sh_1", delta: buildBlockRows(kind, prefix, i, i)[0] });
              await rowGates[i]!.wait();
            }
            if (isClosed()) return;
            send({ type: "text-delta", id: "sh_1", delta: closer });
            send({
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 4 }, outputTokens: { total: 95 } },
            });
            finish();
          });
        });
        gateways.push(gateway);

        const appliedCount = () => (readFileSync(tracePath, "utf8").match(/assistant tail applied/g) ?? []).length;

        try {
          // Run 1: streamed line-by-line starting at 155x79, shrinking to 80x24 while paused at row 80.
          session = await createResizeSession({
            cmd: shellQuote(FX_BIN),
            cwd: workspace,
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-tall-shrink-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_SKIP_ONBOARDING: "1",
              FX_AUTO_UPGRADE: "0",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_PERMISSION_MODE: "ask",
              FX_SOUND: "0",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "transcript,resize,scroll",
              NO_COLOR: "1",
            },
            width: 155,
            height: 79,
            stderrPath,
          });
          const active = session;
          await active.waitForComposer(TIMEOUT);
          await active.sendText("stream 95 rows");
          await active.waitForText("INTRO_LINE", TIMEOUT);

          // Deliver rows 1..80 individually while held (hold blocks until closed).
          for (let i = 1; i <= 80; i++) {
            rowGates[i - 1]!.release();
          }
          const progressAt80 = kind === "table" ? "Writing table… 82 rows" : "Writing code… 80 lines";
          await active.waitForText(progressAt80, TIMEOUT);
          const beforeShrinkLen = readFileSync(tracePath, "utf8").length;

          await active.resizeWindow(80, 24, 0);
          await waitForFileState(
            tracePath,
            (text) => text.slice(beforeShrinkLen).includes("settled_reset_committed"),
            TIMEOUT,
          );
          const shrunkPane = await active.capturePane();
          expect(shrunkPane).toContain("INTRO_LINE");
          expect(shrunkPane).not.toContain(`${prefix}01`);
          expect(shrunkPane).not.toContain(`${prefix}80`);

          // Deliver rows 81..94 while held at 80x24: block stays held until close and intro stays visible.
          for (let i = 81; i <= 94; i++) {
            rowGates[i - 1]!.release();
          }
          const progressAt94 = kind === "table" ? "Writing table… 96 rows" : "Writing code… 94 lines";
          await active.waitForText(progressAt94, TIMEOUT);
          const stepPane = await active.capturePane();
          expect(stepPane).toContain("INTRO_LINE");
          expect(stepPane).not.toContain(`${prefix}01`);
          expect(stepPane).not.toContain(`${prefix}94`);

          rowGates[94]!.release();
          rowGates[95]!.release();
          await active.waitForReplyAndTurnEnd("AFTER_PROSE", TIMEOUT);
          const streamedScrollback = await active.captureFullScrollback();
          expectExactlyOnceInOrder(streamedScrollback, prefix, 95);
          const streamedSegment = extractBlockSegment(streamedScrollback, "INTRO_LINE", "AFTER_PROSE");
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          await active.kill();
          session = null;

          // Run 2: separate single delivery at the final 80x24 size for exact comparison.
          const refHome = join(root, "ref-home");
          const refStderr = join(root, "ref-stderr.log");
          mkdirSync(join(refHome, ".fx"), { recursive: true });
          writeFileSync(join(refHome, ".fx", "settings.json"), "{}");
          writeFileSync(refStderr, "");
          session = await createResizeSession({
            cmd: shellQuote(FX_BIN),
            cwd: workspace,
            env: {
              HOME: refHome,
              AI_GATEWAY_API_KEY: "fake-tall-shrink-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_SKIP_ONBOARDING: "1",
              FX_AUTO_UPGRADE: "0",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_PERMISSION_MODE: "ask",
              FX_SOUND: "0",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              NO_COLOR: "1",
            },
            width: 80,
            height: 24,
            stderrPath: refStderr,
          });
          await session.waitForComposer(TIMEOUT);
          await session.sendText("single delivery");
          await session.waitForReplyAndTurnEnd("AFTER_PROSE", TIMEOUT);
          const refScrollback = await session.captureFullScrollback();
          expectExactlyOnceInOrder(refScrollback, prefix, 95);
          const refSegment = extractBlockSegment(refScrollback, "INTRO_LINE", "AFTER_PROSE");
          expect(streamedSegment).toEqual(refSegment);
          expect(reqCount).toBe(2);
          expect(readFileSync(refStderr, "utf8")).toBe("");
        } finally {
          for (const gate of rowGates) gate.release();
        }
      },
      TIMEOUT * 6,
    );
  }

  test(
    "repeated Esc Esc cancellation at row 60 while paused commits received rows once without crashing",
    async () => {
      const cases = [
        { kind: "table" as const, width: 80, height: 24, rows: 60, runs: 3 },
        { kind: "code" as const, width: 155, height: 79, rows: 80, runs: 2 },
      ];
      for (const cfg of cases) {
        for (let run = 0; run < cfg.runs; run++) {
          const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-esc-paused-${cfg.kind}-${run}-`)));
          tempDirs.push(root);
          const home = join(root, "home");
          const workspace = join(root, "workspace");
          const tracePath = join(root, "trace.log");
          const stderrPath = join(root, "stderr.log");
          mkdirSync(join(home, ".fx"), { recursive: true });
          mkdirSync(workspace, { recursive: true });
          writeFileSync(join(home, ".fx", "settings.json"), "{}");
          writeFileSync(tracePath, "");
          writeFileSync(stderrPath, "");

          const prefix = cfg.kind === "table" ? "RTBL" : "RCOD";
          const opener = cfg.kind === "table" ? "Intro prose.\n\n| id | val |\n| --- | --- |\n" : "Intro prose.\n\n```zig\n";
          const rowGates = Array.from({ length: cfg.rows + 1 }, () => createGate());

          const gateway = startDynamicFakeGateway((raw) => {
            if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Cancel title");
            return createHeldSseResponse(rowGates, async (send, _finish, isClosed) => {
              send({ type: "text-delta", id: "esc_1", delta: opener });
              await rowGates[0]!.wait();
              for (let i = 1; i <= cfg.rows; i++) {
                if (isClosed()) return;
                send({ type: "text-delta", id: "esc_1", delta: buildBlockRows(cfg.kind, prefix, i, i)[0] });
                await rowGates[i]!.wait();
              }
            });
          });
          gateways.push(gateway);

          const appliedCount = () => (readFileSync(tracePath, "utf8").match(/assistant tail applied/g) ?? []).length;

          try {
            session = await createResizeSession({
              cmd: shellQuote(FX_BIN),
              cwd: workspace,
              env: {
                HOME: home,
                AI_GATEWAY_API_KEY: "fake-esc-paused-key",
                VERCEL_OIDC_TOKEN: undefined,
                FX_DISABLE_KEYCHAIN: "1",
                FX_TEST_SKIP_ONBOARDING: "1",
                FX_AUTO_UPGRADE: "0",
                FX_MODEL: FAKE_GATEWAY_MODEL,
                FX_PERMISSION_MODE: "ask",
                FX_SOUND: "0",
                FX_GATEWAY_BASE_URL: gateway.baseUrl,
                FX_GATEWAY_CHAT_URL: gateway.chatUrl,
                FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
                FX_TRACE_LOG: tracePath,
                FX_TRACE_SCOPES: "transcript",
                NO_COLOR: "1",
              },
              width: cfg.width,
              height: cfg.height,
              stderrPath,
            });
            const active = session;
            await active.waitForComposer(TIMEOUT);
            await active.sendText("Stream the block.");
            await active.waitForText("Intro prose.", TIMEOUT);

            // Hold blocks until closed: wait for all rows to reach the held-block progress,
            // then cancel via Esc Esc and assert all received rows commit once before Cancelled.
            for (let i = 1; i <= cfg.rows; i++) {
              rowGates[i - 1]!.release();
            }
            const progressAtRows = cfg.kind === "table"
              ? `Writing table… ${cfg.rows + 2} rows`
              : `Writing code… ${cfg.rows} lines`;
            await active.waitForText(progressAtRows, TIMEOUT);
            expect(await active.capturePane()).not.toContain(`${prefix}01`);

            await active.sendInterruptEscapePair(TIMEOUT);
            await active.waitForText("Cancelled", TIMEOUT);
            await active.waitForStableComposer(TIMEOUT);
            for (const gate of rowGates) gate.release();

            const full = await active.captureFullScrollback();
            expectExactlyOnceInOrder(full, prefix, cfg.rows);
            const lastRowIdx = full.lastIndexOf(`${prefix}${String(cfg.rows).padStart(2, "0")}`);
            const cancelIdx = full.lastIndexOf("Cancelled");
            expect(lastRowIdx).toBeGreaterThan(-1);
            expect(cancelIdx).toBeGreaterThan(lastRowIdx);
            expect(readFileSync(stderrPath, "utf8")).toBe("");
            expect(active.isAlive()).toBe(true);
            await active.kill();
            session = null;
          } finally {
            for (const gate of rowGates) gate.release();
          }
        }
      }
    },
    TIMEOUT * 8,
  );

  test(
    "SIGTERM and SIGHUP while a code block or table is held print the received block once before the resume hint",
    async () => {
      for (const cfg of [
        { kind: "code" as const, signal: "SIGTERM" as const },
        { kind: "table" as const, signal: "SIGTERM" as const },
        { kind: "code" as const, signal: "SIGHUP" as const },
        { kind: "table" as const, signal: "SIGHUP" as const },
      ]) {
        const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-sig-held-${cfg.kind}-${cfg.signal}-`)));
        tempDirs.push(root);
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), "{}");
        writeFileSync(stderrPath, "");

        const prefix = cfg.kind === "table" ? "STBL" : "SCOD";
        const opener = cfg.kind === "table"
          ? "Signal intro.\n\n| id | val |\n| --- | --- |\n"
          : "Signal intro.\n\n```python\n";
        const holdGate = createGate();

        const gateway = startDynamicFakeGateway((raw) => {
          if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Signal held title");
          return createHeldSseResponse([holdGate], async (send, _finish, _isClosed) => {
            send({ type: "text-delta", id: "sig_1", delta: opener });
            send({ type: "text-delta", id: "sig_1", delta: buildBlockRows(cfg.kind, prefix, 1, 6).join("") });
            if (cfg.kind === "code") {
              send({ type: "text-delta", id: "sig_1", delta: "open_tail \x1b]52;c;cHdu\x07" });
            }
            await holdGate.wait();
          });
        });
        gateways.push(gateway);

        try {
          session = await createResizeSession({
            cmd: shellQuote(FX_BIN),
            cwd: workspace,
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-sig-held-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_SKIP_ONBOARDING: "1",
              FX_AUTO_UPGRADE: "0",
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_PERMISSION_MODE: "ask",
              FX_SOUND: "0",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
              NO_COLOR: "1",
            },
            width: 80,
            height: 24,
            remainOnExit: true,
            stderrPath,
          });
          const active = session;
          await active.waitForComposer(TIMEOUT);
          await active.sendText("Stream a held block.");
          const wantStatus = cfg.kind === "table" ? "Writing table… 8 rows" : "Writing code… 7 lines";
          await active.waitForText(wantStatus, TIMEOUT);
          expect(await active.capturePane()).not.toContain(`${prefix}01`);

          const pid = active.processPid();
          expect(pid).toBeGreaterThan(0);
          process.kill(pid, cfg.signal);
          expect(await waitForCondition(() => active.paneStatus().dead, TIMEOUT)).toBe(true);
          holdGate.release();

          const full = await active.captureFullScrollback();
          expectExactlyOnceInOrder(full, prefix, 6);
          expect(full).toContain("fx --resume");
          expect(full.lastIndexOf(`${prefix}06`)).toBeLessThan(full.lastIndexOf("fx --resume"));
          expect(full).not.toContain(wantStatus);
          if (cfg.kind === "code") {
            expect(full).toContain("\\x1b]52;c;cHdu\\x07");
          }
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          await active.kill();
          session = null;
        } finally {
          holdGate.release();
        }
      }
    },
    TIMEOUT * 4,
  );
});

describe.skipIf(SKIP)("tui: resize history target bounds and welcome boundary styling", () => {
  const RESIZE_TRACE_SCOPES = "resize,render,paint,scroll,frame_commit,transcript";

  function paneTtyPath(active: TmuxSession): string {
    return active.run(
      ["display-message", "-p", "-t", active.name, "#{pane_tty}"],
      { encoding: "utf8", stdio: "pipe" },
    ).trim();
  }

  function findLastLineMatching(
    lines: string[],
    minIndex: number,
    predicate: (line: string) => boolean,
  ): string | null {
    for (let i = lines.length - 1; i >= minIndex; i--) {
      const line = lines[i];
      if (line !== undefined && predicate(line)) return line;
    }
    return null;
  }

  function createMulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function nextInt(rng: () => number, min: number, max: number): number {
    return min + Math.floor(rng() * (max - min + 1));
  }

  function makeEnv(home: string, gateway: { baseUrl: string; chatUrl: string }, tracePath: string): Record<string, string | undefined> {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: "test-resize-bounds-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "ask",
      FX_SOUND: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: RESIZE_TRACE_SCOPES,
    };
  }

  function setupResizeSandbox(label: string): {
    home: string;
    workspace: string;
    tracePath: string;
    stderrPath: string;
    rawPath: string;
  } {
    const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-resize-bounds-${label}-`)));
    tempDirs.push(root);
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const stderrPath = join(root, "stderr.log");
    writeFileSync(stderrPath, "");
    return {
      home,
      workspace,
      tracePath: join(root, "trace.log"),
      stderrPath,
      rawPath: join(root, "pane-raw.log"),
    };
  }

  test(
    "shrink-resize overshoot after finished turn restores full natural pane instead of blanking",
    async () => {
      const replyLines = Array.from(
        { length: 30 },
        (_, i) => `ITEM_${String(i + 1).padStart(2, "0")}`,
      );
      const reply = `${replyLines.join("\n")}\nEND_MARK`;

      for (const injectDrift of [true, false]) {
        const box = setupResizeSandbox(injectDrift ? "overshoot-drift" : "overshoot-natural");
        const gateway = startDynamicFakeGateway((raw) => {
          if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Title");
          return fakeGatewayFinalText(reply);
        });
        gateways.push(gateway);

        session = await createResizeSession({
          cmd: shellQuote(FX_BIN),
          cwd: box.workspace,
          width: 100,
          height: 46,
          stderrPath: box.stderrPath,
          env: makeEnv(box.home, gateway, box.tracePath),
        });
        const active = session;
        await active.waitForComposer(TIMEOUT);
        await active.sendText("list items");
        await active.waitForReplyAndTurnEnd("END_MARK", TIMEOUT);
        await active.waitForStableComposer(10_000);

        const beforeLines = readTraceLines(box.tracePath).length;
        const settledBefore = countOccurrences(
          existsSync(box.tracePath) ? readFileSync(box.tracePath, "utf8") : "",
          "settled_reset_committed",
        );

        if (injectDrift) {
          // Move tmux's cursor to row 1 without updating fx's shadow grid so
          // the resize cursor probe reports history_row_delta >= total_lines.
          writeFileSync(paneTtyPath(active), "\x1b[1;1H");
        }
        await active.resizeWindow(36, 12, 0);
        await waitForTraceCount(box.tracePath, "settled_reset_committed", settledBefore + 1, TIMEOUT);

        const traceLines = readTraceLines(box.tracePath);
        const measureLine = findLastLineMatching(traceLines, beforeLines, (line) =>
          line.includes("[resize] cursor_measure ") && line.includes("valid=true"),
        );
        expect(measureLine, `missing cursor_measure in ${box.tracePath}`).not.toBeNull();

        const settledIndex = (() => {
          for (let i = traceLines.length - 1; i >= beforeLines; i--) {
            if (traceLines[i]?.includes("settled_reset_committed")) return i;
          }
          return -1;
        })();
        expect(settledIndex).toBeGreaterThanOrEqual(beforeLines);
        const selectLine = findLastLineMatching(
          traceLines.slice(0, settledIndex + 1),
          beforeLines,
          (line) => line.includes("[render] viewport_select "),
        );
        expect(selectLine, `missing viewport_select in ${box.tracePath}`).not.toBeNull();

        const startLine = signedTraceField(selectLine!, "start_line");
        const totalLines = signedTraceField(selectLine!, "total_lines");
        const visibleRows = signedTraceField(selectLine!, "visible_rows");
        const rowsUnused = signedTraceField(selectLine!, "rows_budget_unused");
        const delta = signedTraceField(measureLine!, "history_row_delta");

        if (injectDrift) {
          expect(delta).toBeGreaterThanOrEqual(totalLines);
        }
        expect(totalLines).toBeGreaterThanOrEqual(35);
        expect(visibleRows).toBeGreaterThanOrEqual(6);
        expect(startLine).toBeLessThan(totalLines);
        expect(rowsUnused).toBe(0);
        if (injectDrift) {
          expect(startLine).toBe(totalLines - visibleRows);
        }

        const grid = await active.capturePaneGrid();
        const footer = findFooter(grid);
        expect(footer, `missing footer; pane:\n${grid.join("\n")}`).not.toBeNull();
        const aboveComposer = grid.slice(0, footer!.input);
        const nonBlankAbove = aboveComposer.filter((row) => row.trim().length > 0);
        expect(
          nonBlankAbove.length,
          `pane blank above composer (trace ${box.tracePath}):\n${grid.join("\n")}`,
        ).toBeGreaterThanOrEqual(Math.min(6, visibleRows));
        expect(aboveComposer.join("\n")).toContain("END_MARK");
        expectEmptyStderr(box.stderrPath);

        await active.kill();
        session = null;
      }
    },
    TIMEOUT * 2,
  );

  test(
    "narrowing across welcome line with row_delta 2 does not leak dim style past welcome boundary",
    async () => {
      const box = setupResizeSandbox("welcome-dim-leak");
      const gateway = startDynamicFakeGateway((raw) => {
        if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Title");
        return fakeGatewayFinalText("LINE_ONE\nLINE_TWO\nLINE_THREE\nPLAINMARK");
      });
      gateways.push(gateway);

      // Omit NO_COLOR so the welcome banner's dim style is active. Use height 26
      // so both stable (2-row) and dev (3-row) welcome banners stay fully on
      // screen after opening the slash completion menu below the composer.
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: box.workspace,
        width: 24,
        height: 26,
        stderrPath: box.stderrPath,
        env: makeEnv(box.home, gateway, box.tracePath),
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      await active.sendText("hi");
      await active.waitForReplyAndTurnEnd("PLAINMARK", TIMEOUT);
      await active.waitForStableComposer(10_000);
      const idleFooter = findFooter(await active.capturePaneGrid());
      expect(idleFooter).not.toBeNull();
      const composerRow = idleFooter!.input;

      // Open the slash completion menu below the cursor so narrowing to 16x15
      // puts the unstyled reply line LINE_TWO at row 1 while expected_reflow_row
      // stays at the composer row above the menu.
      active.run(["send-keys", "-t", active.name, "-l", "/he"], { stdio: "pipe" });
      await active.waitForText("Commands", TIMEOUT);
      await active.waitForText("/theme", TIMEOUT);

      const beforeGrid = await active.capturePaneGrid();
      expect(beforeGrid[0], `welcome banner scrolled off top:\n${beforeGrid.join("\n")}`).toContain("𝒇x");
      expect(beforeGrid[composerRow], `composer shifted from row ${composerRow}:\n${beforeGrid.join("\n")}`).toContain("/he");

      const promptRow = beforeGrid.findIndex((row) => row.includes("┃ hi"));
      expect(promptRow).toBeGreaterThanOrEqual(2);
      const welcomeRows = promptRow - 1;
      let extraWrapRows = 0;
      for (let i = 0; i < welcomeRows; i++) {
        if (Array.from(beforeGrid[i]!.trimEnd()).length > 16) extraWrapRows += 1;
      }

      active.startPaneOutputCapture(box.rawPath);
      const beforeLines = readTraceLines(box.tracePath).length;
      const settledBefore = countOccurrences(
        existsSync(box.tracePath) ? readFileSync(box.tracePath, "utf8") : "",
        "settled_reset_committed",
      );

      // expected_reflow_row = (composerRow + 1) + extraWrapRows, and tmux
      // shifts the cursor up by 1 row on 24x26->16x15, so placing the cursor at
      // composerRow + extraWrapRows yields history_row_delta = 2 on both stable
      // (35-col, +1 wrap) and dev (49-col, +2 wraps) welcome banners.
      const driftRow = composerRow + extraWrapRows;
      writeFileSync(paneTtyPath(active), `\x1b[${driftRow};1H`);
      await active.resizeWindow(16, 15, 0);

      const lightReady = await waitForCondition(() => {
        const lines = readTraceLines(box.tracePath).slice(beforeLines);
        let originIdx = -1;
        for (let i = 0; i < lines.length; i++) {
          if (lines[i]?.includes("[resize] viewport_history_origin ")) {
            originIdx = i;
            break;
          }
        }
        if (originIdx < 0) return false;
        for (let i = originIdx + 1; i < lines.length; i++) {
          if (lines[i]?.includes("[frame_commit] wire_frame ")) return true;
        }
        return false;
      }, TIMEOUT);
      expect(lightReady, `light frame wire_frame missing in ${box.tracePath}`).toBe(true);

      const settledBeforeCapture = countOccurrences(
        readFileSync(box.tracePath, "utf8"),
        "settled_reset_committed",
      );
      const lightEsc = await active.capturePaneEscapes();

      await waitForTraceCount(box.tracePath, "settled_reset_committed", settledBefore + 1, TIMEOUT);

      const traceLines = readTraceLines(box.tracePath);
      const measureLine = findLastLineMatching(traceLines, beforeLines, (line) =>
        line.includes("[resize] cursor_measure ") && line.includes("valid=true"),
      );
      expect(measureLine, `missing cursor_measure in ${box.tracePath}`).not.toBeNull();
      expect(signedTraceField(measureLine!, "history_row_delta")).toBe(2);

      const originLine = traceLines.slice(beforeLines).find((line) =>
        line.includes("[resize] viewport_history_origin ") && line.includes("row_delta=2"),
      );
      expect(originLine, `missing viewport_history_origin in ${box.tracePath}`).toBeDefined();
      expect(originLine!).toContain("endpoint=containing_row");

      const prefixOmitted = traceLines.slice(beforeLines).some((line) =>
        line.includes("[resize] viewport_history_prefix_omitted "),
      );
      expect(prefixOmitted).toBe(false);

      if (settledBeforeCapture === settledBefore) {
        const lineTwoStyle = styleOfWord(lightEsc, "LINE_TWO");
        const lineThreeStyle = styleOfWord(lightEsc, "LINE_THREE");
        expect(lineTwoStyle, `LINE_TWO missing in light pane:\n${lightEsc}`).not.toBeNull();
        expect(lineThreeStyle, `LINE_THREE missing in light pane:\n${lightEsc}`).not.toBeNull();
        expect(lineTwoStyle!.fg).toBe("");
        expect(lineTwoStyle!.fg).toBe(lineThreeStyle!.fg);
      }

      await waitForCondition(
        () => existsSync(box.rawPath) && readFileSync(box.rawPath, "utf8").includes("\x1b[2J"),
        2_000,
      );
      const raw = existsSync(box.rawPath) ? readFileSync(box.rawPath, "utf8") : "";
      const clearIdx = raw.indexOf("\x1b[2J");
      const lightRaw = clearIdx >= 0 ? raw.slice(0, clearIdx) : raw;
      expect(lightRaw).toContain("LINE_TWO");
      expect(lightRaw).not.toMatch(/38;5;24[57]m[^\x1b]*LINE_TWO/);
      expectEmptyStderr(box.stderrPath);
    },
    TIMEOUT * 2,
  );

  test(
    "outside fuzz (20 fixed seeds): shrink-resize never blanks or mis-offsets transcript",
    async () => {
      const box = setupResizeSandbox("fuzz-20");
      let turnIndex = 0;
      const gateway = startDynamicFakeGateway((raw) => {
        if (raw.includes("Generate a short title")) return fakeGatewayFinalText("Title");
        turnIndex += 1;
        if (turnIndex === 1) {
          const rows = Array.from({ length: 32 }, (_, i) => `FZ_${String(i + 1).padStart(2, "0")}`);
          return fakeGatewayFinalText(`${rows.join("\n")}\nFZ_END_1`);
        }
        return fakeGatewayFinalText(`FOLLOW_${turnIndex}_A\nFOLLOW_${turnIndex}_B\nFZ_END_${turnIndex}`);
      });
      gateways.push(gateway);

      let curCols = 100;
      let curRows = 42;
      session = await createResizeSession({
        cmd: shellQuote(FX_BIN),
        cwd: box.workspace,
        width: curCols,
        height: curRows,
        stderrPath: box.stderrPath,
        env: makeEnv(box.home, gateway, box.tracePath),
      });
      const active = session;
      await active.waitForComposer(TIMEOUT);
      await active.sendText("seed transcript");
      await active.waitForReplyAndTurnEnd("FZ_END_1", TIMEOUT);
      await active.waitForStableComposer(10_000);

      const tty = paneTtyPath(active);
      let seedsCompleted = 0;
      const failures: string[] = [];

      for (let seed = 20261600; seed <= 20261619; seed++) {
        const rng = createMulberry32(seed);
        if (seed === 20261610) {
          await active.sendText("second turn");
          await active.waitForReplyAndTurnEnd("FZ_END_2", TIMEOUT);
          await active.waitForStableComposer(10_000);
        }

        // Two resize transitions per seed (40 total), alternating between wide
        // / tall anchors and narrowed / shrunk viewports so probe drift is tested
        // across many shrink, grow, and narrow orderings.
        for (let step = 0; step < 2; step++) {
          let nextCols = curCols;
          let nextRows = curRows;
          if (step === 0 && (seed - 20261600) % 2 === 0) {
            nextCols = nextInt(rng, 24, 52);
            nextRows = nextInt(rng, 10, 16);
          } else if (step === 1 && (seed - 20261600) % 2 === 0) {
            nextCols = nextInt(rng, 68, 104);
            nextRows = nextInt(rng, 30, 44);
          } else {
            nextCols = nextInt(rng, 24, 104);
            nextRows = nextInt(rng, 10, 44);
          }
          if (nextCols === curCols && nextRows === curRows) {
            nextCols = curCols > 24 ? curCols - 2 : curCols + 2;
          }

          const isShrink = nextRows < curRows || nextCols < curCols;
          const injectDrift = isShrink && rng() < 0.45;
          const beforeLines = readTraceLines(box.tracePath).length;
          const settledBefore = countOccurrences(
            existsSync(box.tracePath) ? readFileSync(box.tracePath, "utf8") : "",
            "settled_reset_committed",
          );

          if (injectDrift) {
            const seq = rng() < 0.5 ? "\x1b[1;1H" : "\x1b[99A";
            writeFileSync(tty, seq);
          }
          await active.resizeWindow(nextCols, nextRows, 0);
          await waitForTraceCount(
            box.tracePath,
            "settled_reset_committed",
            settledBefore + 1,
            TIMEOUT,
          );
          curCols = nextCols;
          curRows = nextRows;

          if (active.paneStatus().dead) {
            failures.push(`seed=${seed} step=${step} pane exited unexpectedly`);
            break;
          }
          const stderrText = readFileSync(box.stderrPath, "utf8");
          if (stderrText.length > 0) {
            failures.push(`seed=${seed} step=${step} stderr=${stderrText}`);
            break;
          }

          const traceLines = readTraceLines(box.tracePath);
          let settledIndex = -1;
          for (let i = traceLines.length - 1; i >= beforeLines; i--) {
            if (traceLines[i]?.includes("settled_reset_committed")) {
              settledIndex = i;
              break;
            }
          }
          const selectLine = settledIndex >= beforeLines
            ? findLastLineMatching(
              traceLines.slice(0, settledIndex + 1),
              beforeLines,
              (line) => line.includes("[render] viewport_select "),
            )
            : null;
          if (selectLine !== null) {
            const startLine = signedTraceField(selectLine, "start_line");
            const totalLines = signedTraceField(selectLine, "total_lines");
            const visibleRows = signedTraceField(selectLine, "visible_rows");
            if (totalLines > 0 && visibleRows >= 1) {
              if (startLine >= totalLines) {
                failures.push(
                  `seed=${seed} step=${step} size=${curCols}x${curRows} drift=${injectDrift} start_line=${startLine} total_lines=${totalLines} visible_rows=${visibleRows}`,
                );
                break;
              }
              const grid = await active.capturePaneGrid();
              const footer = findFooter(grid);
              if (footer !== null) {
                const nonBlank = grid.slice(0, footer.input).filter((row) => row.trim().length > 0).length;
                if (nonBlank === 0) {
                  failures.push(
                    `seed=${seed} step=${step} size=${curCols}x${curRows} drift=${injectDrift} blank pane above composer`,
                  );
                  break;
                }
              }
            }
          }
        }
        if (failures.length > 0) break;
        seedsCompleted += 1;
      }

      expect(failures, `trace=${box.tracePath}`).toEqual([]);
      expect(seedsCompleted).toBe(20);
      expectEmptyStderr(box.stderrPath);
    },
    TIMEOUT * 4,
  );
});
