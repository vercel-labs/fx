import { execFileSync } from "node:child_process";
import { afterEach, describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv } from "../evals/eval-helpers";
import { firstFrameCommitEnd, frameIndexAt, joinStdout, sequenceOffsets, TAPE_BYTES_COLUMNS, TAPE_BYTES_ROWS, tapeBytes } from "./render-lab/joined-stdout";
import { readTapeFrames, readWholeStdoutFrames, readWholeTape, stdoutFrames, type TapeFrame } from "./render-lab/tape";
import {
  assertPaneContains,
  assertSingleFooter,
} from "./tui-render-assertions";
import {
  FAKE_GATEWAY_MODEL,
  hasEmptyComposer,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
} from "./tmux-helpers";
import { execFxSync } from "./fx-spawn";

const SKIP = !tmuxAvailable();
const TIMEOUT = 45_000;
const TRACE_SCOPES =
  "paint,render,scroll,footer.clean,input,resize,frame_layout,frame_plan,frame_diff,frame_commit,frame_owner_violation";
const TRANSIENT_ACTIVITY_CAPTURE_TARBALL = "/private/tmp/fx-render-bug-20260510-073148.tar.gz";
const TRANSIENT_ACTIVITY_CAPTURE_DIR = "/private/tmp/fx-render-bug-20260510-073148";
const READ_ONLY_TOOLS_CAPTURE_TARBALL = join(
  import.meta.dirname,
  "fixtures",
  "fx-render-bug-20260510-075848.tar.gz",
);

let session: TmuxSession | null = null;
const workDirs: string[] = [];

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  for (const dir of workDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function launch(options: {
  recordInput?: boolean;
  syncUpdates?: "0" | "1";
} = {}): Promise<{
  session: TmuxSession;
  tapePath: string;
  goldenPath: string;
  tracePath: string;
}> {
  const workDir = mkdtempSync(join(tmpdir(), "fx-render-replay-"));
  workDirs.push(workDir);

  const tapePath = join(workDir, "render.fxtape");
  const goldenPath = join(workDir, "grid.txt");
  const tracePath = join(workDir, "trace.log");
  mkdirSync(join(workDir, ".fx"), { recursive: true });
  writeFileSync(
    join(workDir, ".fx", "settings.json"),
    JSON.stringify({}),
  );

  const s = await TmuxSession.create({
    cmd: `env -u AI_GATEWAY_API_KEY -u VERCEL_OIDC_TOKEN FX_DISABLE_KEYCHAIN=1 FX_TEST_SKIP_ONBOARDING=1 ${shellQuote(FX_BIN)}`,
    cwd: workDir,
    width: 88,
    height: 30,
    env: {
      HOME: workDir,
      FX_RECORD: tapePath,
      ...(options.recordInput ? { FX_RECORD_INPUT: "1" } : {}),
      ...(options.syncUpdates ? { FX_SYNC_UPDATES: options.syncUpdates } : {}),
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: TRACE_SCOPES,
    },
  });
  session = s;
  await s.waitForComposer(10_000);
  return { session: s, tapePath, goldenPath, tracePath };
}

function parseReplayJson(output: string): {
  frame_count: number;
  resize_count: number;
  stdout_bytes: number;
} {
  return JSON.parse(output.trim());
}

async function launchAutomaticRecording(options: {
  silentBanner?: boolean;
} = {}): Promise<{
  session: TmuxSession;
  tapePath: string;
  goldenPath: string;
  tracePath: string;
  home: string;
}> {
  const workDir = mkdtempSync("/tmp/fx-render-auto-replay-");
  workDirs.push(workDir);
  const home = join(workDir, "home");
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({}),
  );

  const goldenPath = join(workDir, "grid.txt");
  const tracePath = join(workDir, "trace.log");
  const s = await TmuxSession.create({
    cmd: `env -u AI_GATEWAY_API_KEY -u VERCEL_OIDC_TOKEN FX_DISABLE_KEYCHAIN=1 FX_TEST_SKIP_ONBOARDING=1 ${shellQuote(FX_BIN)}`,
    cwd: workDir,
    width: 180,
    height: 36,
    env: {
      HOME: home,
      FX_DEBUG_RECORD: "1",
      ...(options.silentBanner
        ? { FX_DEBUG_RECORD_SILENT_BANNER: "1" }
        : {}),
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: TRACE_SCOPES,
    },
  });
  session = s;
  if (!options.silentBanner) {
    await s.waitForText("visual terminal capture:", 10_000);
  }
  await s.waitForComposer(10_000);
  const recordingsDir = join(home, ".fx", "recordings");
  const tapes = readdirSync(recordingsDir).filter((name) =>
    name.endsWith(".fxtape")
  );
  if (tapes.length !== 1) {
    throw new Error(`expected one automatic tape, found ${tapes.length}`);
  }
  const tapePath = join(recordingsDir, tapes[0]!);
  return { session: s, tapePath, goldenPath, tracePath, home };
}

describe("tui: render record/replay", () => {
  test.skipIf(!existsSync(TRANSIENT_ACTIVITY_CAPTURE_TARBALL) && !existsSync(join(TRANSIENT_ACTIVITY_CAPTURE_DIR, "bug.fxtape")))(
    "replays transient activity capture without layout validation failures",
    () => {
      const failures: string[] = [];
      let captureDir = TRANSIENT_ACTIVITY_CAPTURE_DIR;
      if (!existsSync(join(captureDir, "bug.fxtape"))) {
        const workDir = mkdtempSync(join(tmpdir(), "fx-render-capture-"));
        workDirs.push(workDir);
        execFileSync("tar", ["-xzf", TRANSIENT_ACTIVITY_CAPTURE_TARBALL, "-C", workDir]);
        captureDir = join(workDir, "fx-render-bug-20260510-073148");
      }

      const tapePath = join(captureDir, "bug.fxtape");
      const workDir = mkdtempSync(join(tmpdir(), "fx-render-capture-replay-"));
      workDirs.push(workDir);
      const goldenPath = join(workDir, "grid.txt");
      const tracePath = join(workDir, "trace.log");

      const replayJsonOutput = execFxSync(["replay", tapePath, "--json"], {
        encoding: "utf8",
      });
      const replay = parseReplayJson(replayJsonOutput);
      expect(replay.frame_count).toBe(504);
      expect(replay.resize_count).toBe(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);

      execFxSync(["replay", tapePath, "--golden", goldenPath], {
        env: fxChildEnv({
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: TRACE_SCOPES,
        }),
      });
      const trace = readTrace(tracePath);
      expect(trace).not.toContain("viewport_validation_clamped");
      expect(trace).not.toContain("layout_refine_failed");
      expect(trace).not.toContain("WriteOutsideBand");
      expect(trace).not.toContain("frame_owner_violation");

      const gridText = readFileSync(goldenPath, "utf8");
      assertSingleFooter(gridText.replace(/\n$/, "").split("\n"), failures, "transient activity replay grid");
      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "composer frames restore the visible cursor after synchronized updates",
    async () => {
      const launched = await launch({ recordInput: true, syncUpdates: "1" });
      session = launched.session;

      for (const draft of ["w", "wh", "why"]) {
        await session.sendLiteral(draft.at(-1)!);
        await session.waitForText(draft, 5_000);
      }

      const frames = await readWholeTape(launched.tapePath, TIMEOUT);
      let previous_input_index = -1;
      for (const byte of ["w", "h", "y"]) {
        const input_index = frames.findIndex(
          (frame, index) =>
            index > previous_input_index &&
            frame.kind === 2 &&
            frame.payload.toString("binary") === byte,
        );
        expect(input_index).toBeGreaterThan(previous_input_index);
        previous_input_index = input_index;

        const output_index = frames.findIndex(
          (frame, index) => index > input_index && frame.kind === 1,
        );
        const next_input_index = frames.findIndex(
          (frame, index) => index > input_index && frame.kind === 2,
        );
        expect(output_index).toBeGreaterThan(input_index);
        if (next_input_index >= 0) expect(output_index).toBeLessThan(next_input_index);
        expectCursorShownAfterSyncEnd(stdoutAfterInput(frames, input_index));
      }

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("why");
      execFxSync(["replay", launched.tapePath, "--golden", launched.goldenPath]);
      const grid = readFileSync(launched.goldenPath, "utf8");
      expect(grid).toContain("why");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "composer frames omit synchronized updates when disabled",
    async () => {
      const launched = await launch({ recordInput: true, syncUpdates: "0" });
      session = launched.session;

      await session.sendLiteral("x");
      await session.waitForText("x", 5_000);

      const stdout = Buffer.concat(
        (await readWholeStdoutFrames(launched.tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString("binary");
      expect(stdout).not.toContain("\x1b[?2026h");
      expect(stdout).not.toContain("\x1b[?2026l");

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("x");
      execFxSync(["replay", launched.tapePath, "--golden", launched.goldenPath]);
      expect(readFileSync(launched.goldenPath, "utf8")).toContain("x");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test(
    "replays read-only tools capture without layout validation failures",
    () => {
      const failures: string[] = [];
      const extractDir = mkdtempSync(join(tmpdir(), "fx-render-read-only-tools-"));
      workDirs.push(extractDir);
      execFileSync("tar", ["-xzf", READ_ONLY_TOOLS_CAPTURE_TARBALL, "-C", extractDir]);
      const captureDir = join(extractDir, "fx-render-bug-20260510-075848");
      const tapePath = join(captureDir, "bug.fxtape");
      const workDir = mkdtempSync(join(tmpdir(), "fx-render-read-only-tools-replay-"));
      workDirs.push(workDir);
      const goldenPath = join(workDir, "grid.txt");
      const tracePath = join(workDir, "trace.log");

      const replayJsonOutput = execFxSync(["replay", tapePath, "--json"], {
        encoding: "utf8",
      });
      const replay = parseReplayJson(replayJsonOutput);
      expect(replay.frame_count).toBe(381);
      expect(replay.resize_count).toBe(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);

      execFxSync(["replay", tapePath, "--golden", goldenPath], {
        env: fxChildEnv({
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: TRACE_SCOPES,
        }),
      });
      const trace = readTrace(tracePath);
      expect(trace).not.toContain("InvalidActivityPlacement");
      expect(trace).not.toContain("viewport_validation_clamped");
      expect(trace).not.toContain("layout_refine_failed");
      expect(trace).not.toContain("WriteOutsideBand");
      expect(trace).not.toContain("frame_owner_violation");

      const gridText = readFileSync(goldenPath, "utf8");
      expect(gridText).toContain("run some tools - read only tool for testing");
      expect(gridText).toContain("Listed .");
      assertSingleFooter(gridText.replace(/\n$/, "").split("\n"), failures, "read-only tools replay grid");
      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "opt-in input recording captures bracketed paste and Return without changing replay",
    async () => {
      const pasted = Array.from(
        { length: 33 },
        (_, index) => `captured input line ${index + 1}: ${"x".repeat(32)}`,
      ).join("\n");
      const authNotice = "auth: fx needs access to Vercel AI Gateway. Run /login to sign in, /provider to use an API key, or set AI_GATEWAY_API_KEY.";
      const launched = await launch({ recordInput: true });
      session = launched.session;

      await session.pasteText(pasted);
      await session.waitForText("[Pasted text #1, 33 lines]", 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("auth: fx needs access", 5_000);
      expect((await session.captureFullScrollback()).replace(/\s+/g, " ")).toContain(authNotice);

      const stdin = (await readWholeTape(launched.tapePath, TIMEOUT))
        .filter((frame) => frame.kind === 2)
        .map((frame) => frame.payload.toString("binary"))
        .join("");
      const recordedPaste = `\x1b[200~${pasted.replaceAll("\n", "\r")}\x1b[201~`;
      const pasteEnd = stdin.indexOf(recordedPaste) + recordedPaste.length;
      expect(pasteEnd).toBeGreaterThanOrEqual(recordedPaste.length);
      expect(stdin.slice(pasteEnd)).toMatch(/^(?:\x1b\[\?[\d;]*c)*\r/);

      execFxSync(["replay", launched.tapePath, "--golden", launched.goldenPath]);
      expect(
        readFileSync(launched.goldenPath, "utf8").replaceAll("|", " ").replace(/\s+/g, " "),
      ).toContain(authNotice);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "recorded stdout and resize bytes replay to a valid final grid",
    async () => {
      const failures: string[] = [];
      const marker = "replay_marker_visible";
      const inputTail = "replay_input_tail_visibl";
      const launched = await launch();
      session = launched.session;

      await session.sendText(marker);
      await session.waitForText("fx needs access to Vercel AI Gateway", 5_000);
      await session.sendKeys("C-u");
      await session.sendText("/allowlist");
      await session.waitForText("* allowlist: effective", 5_000);
      await session.sendKeys("-l 'replay_input_tail_visible'");
      await session.waitForText(inputTail, 5_000);
      await session.resizeWindow(64, 24);
      await session.resizeWindow(116, 36);
      await session.resizeWindow(88, 30);

      const replayJsonOutput = execFxSync(
        ["replay", launched.tapePath, "--json"],
        { encoding: "utf8" },
      );
      const replay = parseReplayJson(replayJsonOutput);
      if (replay.frame_count <= 0) failures.push("replay reported no frames");
      if (replay.stdout_bytes <= 0) failures.push("replay reported no stdout bytes");
      if (replay.resize_count < 3) failures.push("replay reported too few resize frames");

      execFxSync(["replay", launched.tapePath, "--golden", launched.goldenPath]);
      const gridText = readFileSync(launched.goldenPath, "utf8");
      const grid = gridText.replace(/\n$/, "").split("\n");
      assertPaneContains(gridText, inputTail, failures, "replay grid");
      assertSingleFooter(grid, failures, "replay grid");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      // The checks below read the tape, which is whole only once fx has
      // exited; this throws when fx has not exited within 5 s.
      await session.waitForSessionEnd(5_000);
      session = null;

      assertNoPostFrameScrollSplits(launched.tapePath, failures);
      assertNoFooterlessCapturedRepaintSplit(launched.tapePath, failures);
      assertResizeResetFrames(launched.tapePath, failures);
      assertNoPostFrameNestedSync(launched.tapePath, failures);

      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "automatic recording writes a private tape under the test home",
    async () => {
      const failures: string[] = [];
      const marker = "automatic_recording_marker";
      const inputTail = "automatic_recording_input_tail";
      const launched = await launchAutomaticRecording();
      session = launched.session;

      expect(launched.tapePath.startsWith(join(launched.home, ".fx", "recordings"))).toBe(true);
      expect(statSync(launched.tapePath).mode & 0o077).toBe(0);
      expect(await session.captureFullScrollback()).toContain(
        "visual terminal capture:",
      );
      await session.sendText(marker);
      await session.waitForText("fx needs access to Vercel AI Gateway", 5_000);
      await session.sendKeys(`-l '${inputTail}'`);
      await session.waitForText(inputTail, 5_000);
      await session.resizeWindow(120, 28);

      const replayJsonOutput = execFxSync(
        ["replay", launched.tapePath, "--json"],
        { encoding: "utf8" },
      );
      const replay = parseReplayJson(replayJsonOutput);
      if (replay.resize_count < 1) failures.push("replay reported no resize frame");

      execFxSync(["replay", launched.tapePath, "--golden", launched.goldenPath]);
      const gridText = readFileSync(launched.goldenPath, "utf8");
      assertPaneContains(gridText, inputTail, failures, "automatic recording replay grid");

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      await session.waitForSessionEnd(5_000);
      session = null;

      expect(failures).toEqual([]);
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "silent automatic recording hides its banner inline but keeps it in Ctrl-O",
    async () => {
      const marker = "silent_automatic_recording_marker";
      const launched = await launchAutomaticRecording({ silentBanner: true });
      session = launched.session;

      expect(await session.captureFullScrollback()).not.toContain(
        "visual terminal capture:",
      );
      expect(statSync(launched.tapePath).mode & 0o077).toBe(0);

      await session.sendKeys("C-o");
      await session.waitForText("esc close · pgup/pgdn scroll", 5_000);
      await session.waitForText("visual terminal capture:", 5_000);
      await session.sendKeys("C-o");
      await session.waitForComposer(5_000);
      expect(await session.captureFullScrollback()).not.toContain(
        "visual terminal capture:",
      );

      await session.sendText(marker);
      await session.waitForText("fx needs access to Vercel AI Gateway", 5_000);
      execFxSync([
        "replay",
        launched.tapePath,
        "--golden",
        launched.goldenPath,
      ]);
      expect(readFileSync(launched.goldenPath, "utf8")).toContain(marker);

      await session.sendKeys("C-u");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(5_000)).toBe(true);
      session = null;
    },
    TIMEOUT,
  );

  test.skipIf(SKIP)(
    "frame trace scopes are metadata-only during prompt resize and replay",
    async () => {
      const forbiddenPrompt = "trace_secret_prompt_token_6179";
      const forbiddenTokens = [
        forbiddenPrompt,
        "fx needs access to Vercel AI Gateway",
        "footer row preview secret",
        "shimmer label secret",
        "command output secret",
        "clipboard secret",
        "https://secret.example/osc",
      ];
      const launched = await launch();
      session = launched.session;

      await session.sendText(forbiddenPrompt);
      await session.waitForText("fx needs access to Vercel AI Gateway", 5_000);
      await session.resizeWindow(72, 24);
      await session.sendKeys("C-u");
      await session.sendText("/allowlist");
      await session.waitForText("* allowlist: effective", 5_000);
      const trace = await waitForTrace(
        launched.tracePath,
        (text) =>
          text.includes("[frame_plan]") &&
          text.includes("[frame_layout]") &&
          text.includes("[frame_diff]") &&
          text.includes("[frame_commit]"),
        10_000,
      );

      assertTraceSafety(trace, forbiddenTokens, [
        "[frame_plan]",
        "[frame_layout]",
        "[frame_diff]",
        "[frame_commit]",
        "footer_layout",
      ]);
      expect(trace).not.toContain("shadow_cross_check_failed");
      expect(trace).not.toContain("state=shadow_feed_failed");
      expect(trace).not.toContain("viewport_validation_clamped");
      assertTraceSafety(
        `${trace}\n0 [frame_owner_violation] row=3 col=1 previous_owner=activity next_owner=transcript policy=same_owner reason=owner_conflict invalidation=resize\n0 [paint] shimmer_surface_paint row=3 visible=true over_footer=false label_bytes=20 label_hash=abcd`,
        forbiddenTokens,
        ["[frame_owner_violation]", "shimmer_surface_paint"],
      );

      await session.sendText("/quit");
      const exited = await session.waitForSessionEnd(5_000);
      expect(exited).toBe(true);
      session = null;
    },
    TIMEOUT,
  );
});

function assertTraceSafety(
  trace: string,
  forbiddenTokens: string[],
  requiredMarkers: string[],
): void {
  for (const marker of requiredMarkers) {
    expect(trace).toContain(marker);
  }
  for (const token of forbiddenTokens) {
    expect(trace).not.toContain(token);
  }
  const unsafeRowDump = /\b(row_text|row_preview|terminal_row|full_row)=/.exec(trace);
  expect(unsafeRowDump).toBeNull();
}

async function waitForTrace(
  path: string,
  predicate: (trace: string) => boolean,
  timeoutMs: number,
): Promise<string> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const trace = readTraceIfExists(path);
    if (predicate(trace)) return trace;
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(`timed out waiting for trace predicate\n${readTraceIfExists(path)}`);
}

function readTrace(path: string): string {
  expect(existsSync(path)).toBe(true);
  const trace = readFileSync(path, "utf8");
  expect(trace.length).toBeGreaterThan(0);
  return trace;
}

function readTraceIfExists(path: string): string {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return "";
  }
}

function assertNoPostFrameScrollSplits(path: string, failures: string[]): void {
  const frames = stdoutFrames(path);
  for (let i = 0; i < frames.length; i++) {
    const text = frames[i]!.payload.toString("binary");
    const prev = i > 0 ? frames[i - 1]!.payload.toString("binary") : "";
    if (/^\x1b\[\d+;1H$/.test(prev) && /^\n+$/.test(text)) {
      failures.push(`standalone terminal scroll split at stdout frames ${frames[i - 1]!.index}-${frames[i]!.index}`);
    }
    if (/^\x1b\[\d+;1H\n+$/.test(text)) {
      failures.push(`standalone terminal scroll payload at stdout frame ${frames[i]!.index}`);
    }
  }
}

const SCREEN_CLEAR = "\x1b[2J\x1b[3J";
// fx's reset after a resize: the screen clear between an SGR reset and the
// cursor's move home.
const TERMINAL_RESET = `\x1b[0m${SCREEN_CLEAR}\x1b[H`;
const CLEAR_SCROLLBACK = "\x1b[3J";

function assertNoFooterlessCapturedRepaintSplit(path: string, failures: string[]): void {
  // The writes keep their shape: a write that holds only an end marker, and
  // the footer in the write after it. The clear is read over the joined
  // writes, so a clear that two writes split counts for the write that ends
  // it (FXC-4009).
  const stdout = joinStdout(readTapeFrames(path));
  const frames = stdout.frames;
  for (let i = 1; i + 1 < frames.length; i++) {
    const syncEnd = frames[i]!.payload.toString("binary");
    const footer = frames[i + 1]!.payload.toString("utf8");
    if (syncEnd !== "\x1b[?2026l" || !/┃|\[\d+\/\d+\]\s┃/.test(footer)) continue;
    const clearAt = stdout.text.lastIndexOf(SCREEN_CLEAR, stdout.starts[i]! - SCREEN_CLEAR.length);
    if (clearAt >= 0 && clearAt + SCREEN_CLEAR.length > stdout.starts[i - 1]!) {
      failures.push(`captured repaint exposed footerless sync split at stdout frames ${frames[i - 1]!.index}-${frames[i + 1]!.index}`);
    }
  }
}

function assertResizeResetFrames(path: string, failures: string[]): void {
  const frames = readTapeFrames(path);
  // Read over the joined writes, so a frame commit or a reset that two writes
  // split still counts (FXC-4005, FXC-4009). A reset counts at the write that
  // ends it.
  const stdout = joinStdout(frames);
  const commitEnd = firstFrameCommitEnd(stdout);
  const resetStarts = sequenceOffsets(stdout, TERMINAL_RESET);
  const resetClears = new Set(resetStarts.map((start) => start + TERMINAL_RESET.indexOf(CLEAR_SCROLLBACK)));
  for (const clear of sequenceOffsets(stdout, CLEAR_SCROLLBACK)) {
    if (!resetClears.has(clear)) {
      failures.push(`resize reset used an unexpected clear sequence at tape frame ${stdout.frames[frameIndexAt(stdout, clear)]!.index}`);
    }
  }
  const resetEnds = resetStarts.map((start) => start + TERMINAL_RESET.length);
  let written = 0;
  let nextReset = 0;
  let seenFrameCommit = false;
  const pendingResizeFrames: number[] = [];
  for (const frame of frames) {
    if (frame.kind === 3 && seenFrameCommit) {
      pendingResizeFrames.push(frame.index);
      continue;
    }
    if (frame.kind !== 1) continue;
    written += frame.payload.length;
    for (; nextReset < resetEnds.length && resetEnds[nextReset]! <= written; nextReset += 1) {
      if (pendingResizeFrames.length === 0) {
        failures.push(`captured terminal reset without a preceding resize at tape frame ${frame.index}`);
      }
      pendingResizeFrames.length = 0;
    }
    if (written >= commitEnd) seenFrameCommit = true;
  }
  if (pendingResizeFrames.length > 0) {
    failures.push(
      `resize frames ${pendingResizeFrames.join(", ")} did not commit a terminal reset`,
    );
  }
}

function assertNoPostFrameNestedSync(path: string, failures: string[]): void {
  // Read over the joined writes, so a marker that two writes split counts
  // once (FXC-4005). The check starts with the write after the one that ends
  // the first frame commit.
  const stdout = joinStdout(readTapeFrames(path));
  const commitEnd = firstFrameCommitEnd(stdout);
  let depth = 0;
  for (const token of stdout.text.matchAll(/\x1b\[\?2026[hl]/g)) {
    const at = frameIndexAt(stdout, token.index);
    if (token[0] === "\x1b[?2026h") {
      const seenFrameCommit = stdout.starts[at]! >= commitEnd;
      if (seenFrameCommit && depth > 0) {
        failures.push(`post-frame nested synchronized update at tape frame ${stdout.frames[at]!.index}`);
      }
      depth += 1;
    } else if (depth > 0) {
      depth -= 1;
    }
  }
}

/// What fx wrote after the input frame at `inputIndex` and before the next
/// input frame, joined, so a paint that the terminal took in two writes reads
/// whole.
function stdoutAfterInput(frames: TapeFrame[], inputIndex: number): string {
  const nextInput = frames.findIndex((frame, index) => index > inputIndex && frame.kind === 2);
  return joinStdout(frames.slice(inputIndex + 1, nextInput >= 0 ? nextInput : undefined)).text;
}

/// The first frame of `payload` opens a synchronized update, hides the
/// cursor, ends the update, and shows the cursor again, in that order, and
/// does not hide it again after that, so the frame leaves it shown. The
/// frame runs from the first `\x1b[?2026h` to the next one, or to the end,
/// so a later frame cannot complete a broken one, and the rest of a frame
/// begun before the input, which holds no `\x1b[?2026h`, does not count.
/// `firstPaintAfter` in `render-lab/joined-stdout.ts` also starts at the
/// first frame after the input.
function expectCursorShownAfterSyncEnd(payload: string): void {
  const begin = payload.indexOf("\x1b[?2026h");
  expect(begin).toBeGreaterThanOrEqual(0);
  const next = payload.indexOf("\x1b[?2026h", begin + 1);
  const frame = payload.slice(begin, next < 0 ? undefined : next);
  const hide = frame.indexOf("\x1b[?25l");
  const end = frame.indexOf("\x1b[?2026l");
  const show = frame.indexOf("\x1b[?25h");
  const shownAtEnd = show >= 0 && frame.indexOf("\x1b[?25l", show) < 0;
  expect({ frame, hide: hide > 0, end: end > hide, show: show > end, shownAtEnd }).toEqual({
    frame,
    hide: true,
    end: true,
    show: true,
    shownAtEnd: true,
  });
}

// FXC-4005: these checks read the 2026 markers in each write on its own, so a
// marker that the terminal took in two writes went unseen.
describe("tui: render tape checks over the joined writes", () => {
  const COMMIT = "\x1b[?2026h\x1b[?25l";
  const END = "\x1b[?2026l";
  let dir: string | null = null;
  afterEach(() => {
    if (dir) rmSync(dir, { recursive: true, force: true });
    dir = null;
  });
  const tapeOf = (frames: { kind: number; payload: string }[]): string => {
    dir ??= mkdtempSync(join(tmpdir(), "fx-render-replay-joined-"));
    const path = join(dir, `tape-${readdirSync(dir).length}.fxtape`);
    writeFileSync(path, tapeBytes(frames));
    return path;
  };
  // Every way to cut `text` into two stdout writes.
  const cutsOf = (text: string): { kind: number; payload: string }[][] =>
    Array.from({ length: text.length - 1 }, (_, at) => [
      { kind: 1, payload: text.slice(0, at + 1) },
      { kind: 1, payload: text.slice(at + 1) },
    ]);

  // FXC-4165: an empty sequence starts at every offset, so the search never
  // ended.
  test("sequenceOffsets refuses an empty sequence", () => {
    const joined = joinStdout(readTapeFrames(tapeOf([{ kind: 1, payload: "ab" }])));
    expect(() => sequenceOffsets(joined, "")).toThrow(RangeError);
    expect(sequenceOffsets(joined, "b")).toEqual([1]);
  });

  // FXC-4135: tapeBytes named a terminal of no columns and no rows, which fx
  // replay refuses.
  test("fx replay takes a tapeBytes tape and draws its writes", () => {
    const tapePath = tapeOf([{ kind: 1, payload: "replayed\r\n" }]);
    const replay = JSON.parse(execFxSync(["replay", tapePath, "--json"], { encoding: "utf8" }));
    expect({ cols: replay.cols, rows: replay.rows, frames: replay.frame_count }).toEqual({ cols: TAPE_BYTES_COLUMNS, rows: TAPE_BYTES_ROWS, frames: 1 });
    const goldenPath = join(dir!, "replayed.golden");
    execFxSync(["replay", tapePath, "--golden", goldenPath]);
    expect(readFileSync(goldenPath, "utf8").split("\n")[0]).toBe(`|${"replayed".padEnd(TAPE_BYTES_COLUMNS)}|`);
  });

  test("the composer cursor check reads a paint that the terminal took in two writes", () => {
    const paint = `${COMMIT}w${END}\x1b[?25h`;
    for (const writes of cutsOf(paint)) {
      const frames = readTapeFrames(tapeOf([{ kind: 2, payload: "w" }, ...writes, { kind: 2, payload: "h" }]));
      expectCursorShownAfterSyncEnd(stdoutAfterInput(frames, 0));
    }
  });

  // FXC-4321: the check found each marker from the first byte, so the end and
  // cursor show of a frame begun before the input matched before the paint.
  test("the composer cursor check skips the rest of a frame begun before the input", () => {
    const paint = `${COMMIT}w${END}\x1b[?25h`;
    for (const [before, after] of cutsOf(`${COMMIT}old${END}\x1b[?25h`)) {
      const frames = readTapeFrames(tapeOf([before!, { kind: 2, payload: "w" }, { kind: 1, payload: `${after!.payload}${paint}` }, { kind: 2, payload: "h" }]));
      expectCursorShownAfterSyncEnd(stdoutAfterInput(frames, 1));
    }
  });

  // FXC-4352: the check found each marker after the one before it across all
  // the writes after the input, so a later frame completed a broken paint.
  test("the composer cursor check refuses a broken paint, alone, twice, or before a valid frame", () => {
    const BEGIN = "\x1b[?2026h";
    const HIDE = "\x1b[?25l";
    const SHOW = "\x1b[?25h";
    const valid = `${COMMIT}w${END}${SHOW}`;
    const refuses = (payload: string): boolean => {
      try {
        expectCursorShownAfterSyncEnd(payload);
        return false;
      } catch {
        return true;
      }
    };
    const broken: [string, string][] = [
      ["noHide", `${BEGIN}w${END}${SHOW}`],
      ["noEnd", `${COMMIT}w${SHOW}`],
      ["noShow", `${COMMIT}w${END}`],
      ["showInside", `${COMMIT}w${SHOW}${END}`],
      ["showInsideAndAfter", `${COMMIT}w${SHOW}${END}${SHOW}`],
      ["hideBefore", `${HIDE}${BEGIN}w${END}${SHOW}`],
      ["endBeforeHide", `${BEGIN}w${END}${HIDE}${SHOW}`],
      ["hideAfterShow", `${COMMIT}w${END}${SHOW}${HIDE}`],
    ];
    for (const [name, paint] of broken) {
      for (const [shape, payload] of [["alone", paint], ["twice", paint + paint], ["before a valid frame", paint + valid]]) {
        expect({ name, shape, refused: refuses(payload) }).toEqual({ name, shape, refused: true });
      }
    }
    // No frame begins at all.
    expect(refuses(`w${END}${SHOW}`)).toBe(true);
    // Only the first frame after the input is the paint: a broken one after
    // it is another check's.
    expect(refuses(valid)).toBe(false);
    expect(refuses(valid + valid)).toBe(false);
    expect(refuses(`${valid}${COMMIT}x${SHOW}${END}`)).toBe(false);
  });

  test("a nested synchronized update after the first frame commit is found wherever a write cut it", () => {
    // The check starts with the write after the one that ends the first frame
    // commit, so the first paint and the nested update are cut apart.
    const first = `${COMMIT}a${END}`;
    const nested = `${COMMIT}b\x1b[?2026hc${END}${END}`;
    for (const [where, frames] of [
      ...cutsOf(nested).map((writes) => [`nested at ${writes[0]!.payload.length}`, [{ kind: 1, payload: first }, ...writes]] as const),
      ...cutsOf(first).map((writes) => [`first commit at ${writes[0]!.payload.length}`, [...writes, { kind: 1, payload: nested }]] as const),
    ]) {
      const failures: string[] = [];
      assertNoPostFrameNestedSync(tapeOf([...frames]), failures);
      expect({ where, failures: failures.length }).toEqual({ where, failures: 1 });
    }
  });

  test("an end marker that a write cut still ends its update", () => {
    for (const writes of cutsOf(`${COMMIT}a${END}${COMMIT}b${END}`)) {
      const failures: string[] = [];
      assertNoPostFrameNestedSync(tapeOf(writes), failures);
      expect({ cut: writes[0]!.payload.length, failures }).toEqual({ cut: writes[0]!.payload.length, failures: [] });
    }
  });

  test("a resize after a frame commit that two writes split needs a terminal reset", () => {
    const reset = "\x1b[0m\x1b[2J\x1b[3J\x1b[H";
    for (const writes of cutsOf(`${COMMIT}a${END}`)) {
      const missing: string[] = [];
      assertResizeResetFrames(tapeOf([...writes, { kind: 3, payload: "" }]), missing);
      expect(missing.some((failure) => failure.includes("did not commit a terminal reset"))).toBe(true);
      const kept: string[] = [];
      assertResizeResetFrames(tapeOf([...writes, { kind: 3, payload: "" }, { kind: 1, payload: `${COMMIT}${reset}${END}` }]), kept);
      expect(kept).toEqual([]);
    }
  });

  // FXC-4009: the reset and the CSI 3 J were matched in each write on its
  // own, so a write that cut one hid it.
  const FIRST_PAINT = { kind: 1, payload: `${COMMIT}a${END}` };
  const cutLabel = (writes: { payload: string }[]): number => writes[0]!.payload.length;

  test("a terminal reset that two writes split answers the resize before it", () => {
    for (const writes of cutsOf(`${COMMIT}${TERMINAL_RESET}rows${END}`)) {
      const failures: string[] = [];
      assertResizeResetFrames(tapeOf([FIRST_PAINT, { kind: 3, payload: "" }, ...writes]), failures);
      expect({ cut: cutLabel(writes), failures }).toEqual({ cut: cutLabel(writes), failures: [] });
    }
  });

  test("a terminal reset with no resize before it fails wherever a write cut it", () => {
    for (const writes of cutsOf(`${COMMIT}${TERMINAL_RESET}rows${END}`)) {
      const failures: string[] = [];
      assertResizeResetFrames(tapeOf([FIRST_PAINT, ...writes]), failures);
      expect({ cut: cutLabel(writes), failures }).toEqual({ cut: cutLabel(writes), failures: [expect.stringContaining("without a preceding resize")] });
    }
  });

  test("a CSI 3 J outside a terminal reset fails wherever a write cut it, also beside a reset", () => {
    for (const text of [`${COMMIT}a${CLEAR_SCROLLBACK}b${END}`, `${COMMIT}${TERMINAL_RESET}a${CLEAR_SCROLLBACK}b${END}`]) {
      for (const writes of cutsOf(text)) {
        const failures: string[] = [];
        assertResizeResetFrames(tapeOf([FIRST_PAINT, { kind: 3, payload: "" }, ...writes]), failures);
        expect({ cut: cutLabel(writes), unexpected: failures.filter((failure) => failure.includes("unexpected clear sequence")).length })
          .toEqual({ cut: cutLabel(writes), unexpected: 1 });
      }
    }
  });

  test("a screen clear that two writes split still counts for a footerless repaint", () => {
    const update = `${COMMIT}rows${SCREEN_CLEAR}more`;
    const footer = { kind: 1, payload: Buffer.from("┃ > ", "utf8").toString("binary") };
    const clearAt = update.indexOf(SCREEN_CLEAR);
    for (let cut = 1; cut < update.length; cut += 1) {
      const failures: string[] = [];
      const writes = [{ kind: 1, payload: update.slice(0, cut) }, { kind: 1, payload: update.slice(cut) }];
      assertNoFooterlessCapturedRepaintSplit(tapeOf([...writes, { kind: 1, payload: END }, footer]), failures);
      // The write before the lone end marker ends the clear unless the cut
      // came after the whole clear.
      const flagged = cut < clearAt + SCREEN_CLEAR.length ? 1 : 0;
      expect({ cut, failures: failures.length }).toEqual({ cut, failures: flagged });
    }
  });
});

/// The text the terminal draws while it underlines or links, as fx wrote it:
/// each run of printed characters between two escape sequences or line ends,
/// with the link it carries, if any.
function underlinedOrLinkedRuns(stdout: string): { text: string; link: string | null }[] {
  const runs: { text: string; link: string | null }[] = [];
  const sequence = /\x1b\[([0-9;:?<>=]*)[ -\/]*([@-~])|\x1b\]([^\x07\x1b]*)(?:\x07|\x1b\\)|\x1b./gy;
  let underline = false;
  let link: string | null = null;
  let run = "";
  const endRun = () => {
    if (run.trim() !== "" && (underline || link !== null)) runs.push({ text: run, link });
    run = "";
  };
  for (let at = 0; at < stdout.length;) {
    if (stdout[at] === "\x1b") {
      sequence.lastIndex = at;
      const match = sequence.exec(stdout);
      if (!match) break;
      endRun();
      if (match[2] === "m") {
        for (const parameter of (match[1] || "0").split(";")) {
          const code = parameter.split(":")[0];
          if (code === "" || code === "0" || code === "24") underline = false;
          else if (code === "4") underline = true;
        }
      } else if (match[3]?.startsWith("8;")) {
        const uri = match[3].slice(match[3].indexOf(";", 2) + 1);
        link = uri === "" ? null : uri;
      }
      at = sequence.lastIndex;
      continue;
    }
    if (stdout[at] === "\r" || stdout[at] === "\n") endRun();
    else run += stdout[at];
    at += 1;
  }
  endRun();
  return runs;
}

// rauchg's report: while a reply streamed on a full screen, fx drew the top
// row with the style of the span open on the row being written at the
// bottom, a heading's underline or a link with its address, and that row
// then went into scrollback with it.
describe.skipIf(SKIP)("tui: streamed Markdown styles stay on their own rows", () => {
  const HEADINGS = [
    "What we learned from the experiment",
    ...Array.from({ length: 12 }, (_, n) => `What step ${n + 1} of the rollout makes worse`),
  ];
  const fillerLink = (n: number) => `https://example.com/filler/${n}`;
  const FILLER = Array.from(
    { length: 60 },
    (_, n) => `- filler line ${n} with **bold ${n}** and a [link ${n}](${fillerLink(n)}) end`,
  ).join("\n");
  const REPLY = [
    `### ${HEADINGS[0]}`,
    "",
    "1. **Externalizing *every* WAL span (T = 0) actually hurts cold recovery (490 ms vs. 420 ms inline auto_vacuum = 2).** Turning 100 tiny 1-3 KiB OLTP commits into 100 separate Blob GETs is slower than reading 24 packed SQLite chunks.",
    "2. **Externalizing directly from SQLite publish() (Option 1) has a painful write-latency tax.** Writing the WAL Blob and then the SQLite pointer row requires **2 serial Blob PUTs per commit**, plus orphan-Blob GC.",
    "3. **Storing only 96-byte pointers eliminates control-DB bloat even with zero SQLite pruning.** See [the RFC](https://example.com/rfc) for the numbers.",
    ...HEADINGS.slice(1).flatMap((heading, n) => [
      "",
      `### ${heading}`,
      "",
      `${n + 1}. **Cost ${n + 1} of the design.** It adds *more* work in this step.`,
      `${n + 2}. Plain words about the step, with nothing styled in them.`,
    ]),
  ].join("\n");

  function streamed(text: string, chunkChars: number, delayMs: number): Response {
    const encoder = new TextEncoder();
    const events: object[] = [];
    for (let at = 0; at < text.length; at += chunkChars) {
      events.push({ type: "text-delta", id: "answer_1", delta: text.slice(at, at + chunkChars) });
    }
    events.push({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } });
    let next = 0;
    return new Response(new ReadableStream({
      async pull(controller) {
        if (next === events.length) {
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
          return;
        }
        await Bun.sleep(delayMs);
        controller.enqueue(encoder.encode(`data: ${JSON.stringify(events[next++])}\n\n`));
      },
    }), { headers: { "content-type": "text/event-stream" } });
  }

  test("no row of a reply streamed on a full screen draws with another row's underline or link", async () => {
    const replies = [streamed(FILLER, 9, 10), streamed(REPLY, 7, 15)];
    const gateway = startDynamicFakeGateway(() => replies.shift() ?? new Response("unexpected request", { status: 500 }));
    const workDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-render-styles-")));
    workDirs.push(workDir);
    const home = join(workDir, "home");
    mkdirSync(home);
    const tapePath = join(workDir, "render.fxtape");
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: workDir,
        width: 134,
        height: 47,
        env: {
          HOME: home,
          TERM: "xterm-256color",
          AI_GATEWAY_API_KEY: "fake-render-styles-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "full-access",
          FX_RECORD: tapePath,
        },
      });
      await session.waitForComposer(10_000);
      await session.sendText("fill the screen");
      await session.waitForPane((pane) => pane.includes("filler line 59") && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
      await session.sendText("so what did we learn?");
      await session.waitForPane((pane) => pane.includes("Plain words about the step") && pane.includes("Cost 12 of the design") && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);

      const frames = await readWholeTape(tapePath, TIMEOUT);
      const stdout = Buffer.concat(frames.filter((frame) => frame.kind === 1).map((frame) => frame.payload)).toString("utf8");
      const linkLabels = new Map<string, string>([["https://example.com/rfc", "the RFC"]]);
      for (let n = 0; n < 60; n += 1) linkLabels.set(fillerLink(n), `link ${n}`);
      const strays = underlinedOrLinkedRuns(stdout).filter(({ text, link }) => {
        const piece = text.trim();
        if (link !== null) return !(linkLabels.get(link) ?? "").includes(piece);
        return !HEADINGS.some((heading) => heading.includes(piece)) && ![...linkLabels.values()].some((label) => label.includes(piece));
      });
      expect(strays).toEqual([]);
    } finally {
      gateway.stop();
    }
  }, 90_000);
});
