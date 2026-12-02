import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, HAS_API_KEY } from "../evals/eval-helpers";
import { onlySessionId, parseCompleteJsonlLines, sessionDir } from "./saved-sessions";
import { closeStatusPanel, lastTranscriptRow, panelSession, readPermissionsPanel, readStatusPanel, showsStatusPanel, waitForStatusPanel } from "./info-panel";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TMUX_SKIP = !tmuxAvailable();
const SKIP = TMUX_SKIP || !HAS_API_KEY;
const TIMEOUT = 30_000;

let session: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
const tempDirs: string[] = [];

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
  if (gateway) { gateway.stop(); gateway = null; }
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function launchAndWait(): Promise<TmuxSession> {
  const root = mkdtempSync(join(tmpdir(), "fx-slash-commands-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  tempDirs.push(root);
  const s = await TmuxSession.create({
    cwd: workspace,
    env: { HOME: home },
  });
  await s.waitForComposer(10_000);
  return s;
}

async function launchNoKeyAndWait(record = false): Promise<{
  terminal: TmuxSession;
  stderrPath: string;
  root: string;
}> {
  const root = mkdtempSync(join(tmpdir(), "fx-slash-commands-no-key-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(home);
  mkdirSync(workspace);
  tempDirs.push(root);
  const terminal = await TmuxSession.create({
    cwd: workspace,
    stderrPath,
    isolated: true,
    env: {
      HOME: home,
      FX_SOUND: "0",
      ...(record ? { FX_RECORD: join(root, "terminal.fxtape"), FX_DEBUG_RECORD_SILENT_BANNER: "1" } : {}),
      AI_GATEWAY_API_KEY: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: undefined,
      FX_TEST_SKIP_ONBOARDING: "1",
      VERCEL_OIDC_TOKEN: undefined,
    },
  });
  await terminal.waitForText("Run /help for commands", 10_000);
  await terminal.waitForStableComposer(10_000);
  return { terminal, stderrPath, root };
}

describe.skipIf(TMUX_SKIP)("tui: no-key slash commands", () => {
  test(
    "/compact with no eligible context leaves no transcript notice",
    async () => {
      const launched = await launchNoKeyAndWait(true);
      session = launched.terminal;
      try {
        await session.sendText("/compact");
        await session.waitForText("No context to compact.", 5_000);
        await session.waitForPane((pane) => !pane.includes("No context to compact."), 5_000);
        await session.waitForComposer(5_000);
        const scrollback = await session.captureFullScrollbackEscapes();
        expect(scrollback).toContain("Run /help for commands");
        expect(scrollback).not.toMatch(/No context to compact|Context:|Compacting/);
        await session.sendKeys("C-o");
        const transcript = await session.waitForText("esc close · pgup/pgdn scroll", 5_000);
        expect(transcript).not.toMatch(/No context to compact|Context:|Compacting/);
        await session.sendKeys("C-o");
        await session.waitForComposer(5_000);
        await session.sendLiteral("composer-after-noop");
        await session.waitForText("composer-after-noop", 5_000);
        expect(session.paneStatus()).toEqual({ dead: false, status: null });
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } catch (error) {
        tempDirs.splice(tempDirs.indexOf(launched.root), 1);
        writeFileSync(join(launched.root, "failure.scrollback.ansi"), await session.captureFullScrollbackEscapes());
        console.error(`no-op evidence retained: ${launched.root}`);
        throw error;
      }
    },
    TIMEOUT,
  );

  test(
    "/undo reports the exact empty state",
    async () => {
      session = await launchAndWait();
      await session.sendText("/undo");
      const pane = await session.waitForText("Nothing to undo.", 5_000);
      expect(pane).toContain("Nothing to undo.");
    },
    TIMEOUT,
  );

  test(
    "/permissions shows the mode and how to change it in a panel and leaves a live composer",
    async () => {
      const launched = await launchNoKeyAndWait();
      session = launched.terminal;

      const panel = await readPermissionsPanel(session, 5_000);
      expect(["ask", "auto"]).toContain(panel.fields.Mode);
      expect(panel.labels.indexOf("Change mode")).toBeGreaterThan(panel.labels.indexOf("Mode"));
      expect(panel.fields["Change mode"]).toBe("/permissions ask, auto, full-access, or reset");
      expect(await session.captureFullScrollback()).not.toContain("* permissions:");

      await session.sendLiteral("composer-still-usable");
      const pane = await session.waitForText("composer-still-usable", 5_000);
      expect(pane).toContain("composer-still-usable");
      expect(session.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  /// A 60x12 shell over `gateway`, recording to a tape, for the tests of the
  /// `/status` panel in a terminal too short for all of it.
  async function launchShortTerminal(name: string): Promise<{ stderrPath: string; tapePath: string }> {
    const root = mkdtempSync(join(tmpdir(), `fx-status-${name}-`));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    const tapePath = join(root, "session.fxtape");
    mkdirSync(home);
    mkdirSync(workspace);
    tempDirs.push(root);
    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      isolated: true,
      width: 60,
      height: 12,
      minimumHistoryLines: 2000,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "status-compact-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway!.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway!.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway!.baseUrl}/coding-agent/v1/models`,
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_PERMISSION_MODE: "auto",
        FX_RECORD: tapePath,
        FX_RECORD_INPUT: "1",
        VERCEL_OIDC_TOKEN: undefined,
        NO_COLOR: "1",
      },
    });
    await session.waitForComposer(10_000);
    return { stderrPath, tapePath };
  }

  /// Rows of `scrollback` that hold a labeled line of the `/status` panel.
  function panelLinesIn(scrollback: string): string[] {
    return scrollback.split("\n").filter((row) =>
      ["Session", "Permissions", "Session grants"].some((label) => new RegExp(`^ {2}${label} {2,}\\S`).test(row)));
  }

  test(
    "compact status panel leaves native scrollback whole",
    async () => {
      gateway = startFakeGateway([]);
      const { stderrPath, tapePath } = await launchShortTerminal("compact");
      expect((await session!.captureFullScrollback()).split("Run /help for commands")).toHaveLength(2);

      // Twelve rows leave the panel room for one line at a time. It scrolls
      // instead of covering the transcript, so the transcript's last row
      // stays in view.
      const kept = lastTranscriptRow((await session!.capturePane()).split("\n"));
      await session!.sendText("/status");
      const panel = await waitForStatusPanel(session!, 5_000);
      expect(panel.labels[0]).toBe("Session");
      expect(panel.labels.at(-1)).toBe("Build");
      expect(panel.fields.Permissions).toBe("auto");
      expect((await session!.capturePane()).split("\n").map((row) => row.trimEnd())).toContain(kept);
      await closeStatusPanel(session!, 5_000);
      await session!.waitForComposer(5_000);
      const scrollback = await session!.captureFullScrollback();
      expect(scrollback.split("Run /help for commands")).toHaveLength(2);
      expect(panelLinesIn(scrollback)).toEqual([]);
      expect(session!.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(5_000)).toBe(true);
      session = null;

      const replay = JSON.parse(execFileSync(FX_BIN, ["replay", tapePath, "--json"], {
        encoding: "utf8",
      }));
      expect(replay.frame_count).toBeGreaterThan(0);
      expect(replay.stdout_bytes).toBeGreaterThan(0);
    },
    // Reading every line takes a ↓ and two captures a line.
    60_000,
  );

  test(
    "compact status panel keeps every transcript row when a turn answers while it is open",
    async () => {
      const held = heldFakeGatewayFinalText();
      gateway = startDynamicFakeGateway((body) =>
        body.includes("slow question") ? held.response : fakeGatewayFinalText("unexpected request"));
      const { stderrPath } = await launchShortTerminal("answer");

      await session!.sendText("slow question");
      await session!.waitForText("Thinking", 10_000);
      await session!.sendText("/status");
      await waitForStatusPanel(session!, 5_000, (shown) => shown.labels[0] === "Session");
      held.release("FIRST_ANSWER_LINE\n\nSECOND_ANSWER_LINE\n\nTHIRD_ANSWER_LINE");
      // The answer shows above the panel, which stays open.
      await session!.waitForText("THIRD_ANSWER_LINE", 10_000);
      expect(showsStatusPanel((await session!.capturePane()).split("\n"))).toBe(true);
      await closeStatusPanel(session!, 5_000);
      await session!.waitForComposer(5_000);

      const scrollback = await session!.captureFullScrollback();
      for (const row of ["Run /help for commands", "┃ slow question", "FIRST_ANSWER_LINE", "SECOND_ANSWER_LINE", "THIRD_ANSWER_LINE"]) {
        expect({ row, count: scrollback.split(row).length - 1 }).toEqual({ row, count: 1 });
      }
      expect(panelLinesIn(scrollback)).toEqual([]);
      expect(session!.paneStatus()).toEqual({ dead: false, status: null });
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP)("tui: slash commands", () => {
  test(
    "/status shows the session, model, and permissions in a panel and Esc closes it",
    async () => {
      session = await launchAndWait();
      const panel = await readStatusPanel(session, 5_000);
      expect(panelSession(panel).id).toMatch(/^[A-Za-z0-9_-]{12}$/);
      expect(panel.fields.Model).toBeTruthy();
      expect(panel.fields.Permissions).toBeTruthy();
      await session.waitForComposer(5_000);
    },
    TIMEOUT,
  );

  test(
    "/settings opens the settings catalog",
    async () => {
      session = await launchAndWait();
      await session.sendText("/settings");
      const pane = await session.waitForText("←→ change", 5_000);
      expect(pane).toContain("Settings");
      expect(pane).toContain("↑↓ navigate");
      expect(pane).not.toContain("[All]");
    },
    TIMEOUT,
  );

  test(
    "/model Enter lists available models inline",
    async () => {
      session = await launchAndWait();
      await session.sendText("/model");
      const pane = await session.waitForText(/anthropic|model/i, 10_000);
      expect(pane.length).toBeGreaterThan(0);
    },
    TIMEOUT,
  );

  test(
    "unknown and removed commands show errors",
    async () => {
      session = await launchAndWait();
      for (const [index, command] of [
        "/foo",
        "/changes",
        "/review",
        "/pr",
        "/issue",
        "/history",
        "/rules",
        "/models",
      ].entries()) {
        await session.sendText(command);
        const expectedCount = index + 1;
        const deadline = Date.now() + 5_000;
        let scrollback = "";
        while (Date.now() < deadline) {
          scrollback = await session.captureFullScrollback();
          const actualCount = scrollback.split("Unknown command. Try /help.").length - 1;
          if (actualCount >= expectedCount) break;
          await Bun.sleep(50);
        }
        expect(
          scrollback.split("Unknown command. Try /help.").length - 1,
        ).toBe(expectedCount);
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(TMUX_SKIP)("tui: loop", () => {
  /// Starts fx on the fake gateway in auto mode, wide enough that a loop's
  /// notices and list rows stay on one line each.
  async function launchLoopTerminal(name: string, env: Record<string, string> = {}, resume?: { root: string; id: string; workspace?: string }): Promise<{ root: string; stderrPath: string }> {
    const root = resume?.root ?? mkdtempSync(join(tmpdir(), `fx-loop-${name}-`));
    const home = join(root, "home");
    const workspace = join(root, resume?.workspace ?? "workspace");
    const stderrPath = join(root, resume ? "resume.stderr.log" : "stderr.log");
    if (!resume) {
      mkdirSync(home);
      tempDirs.push(root);
    }
    mkdirSync(workspace, { recursive: true });
    session = await TmuxSession.create({
      cwd: workspace,
      ...(resume ? { cmd: `${shellQuote(FX_BIN)} session resume ${shellQuote(resume.id)}` } : {}),
      stderrPath,
      isolated: true,
      width: 160,
      height: 40,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "loop-key",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway!.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway!.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway!.baseUrl}/coding-agent/v1/models`,
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_PERMISSION_MODE: "auto",
        VERCEL_OIDC_TOKEN: undefined,
        NO_COLOR: "1",
        ...env,
      },
    });
    await session.waitForComposer(10_000);
    return { root, stderrPath };
  }

  test("loop persists across process exit", async () => {
    let requests = 0;
    gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(`RESUME_LOOP_REPLY_${++requests}`));
    const env = { FX_TEST_LOOP_INTERVAL_MS: "5000" };
    const first = await launchLoopTerminal("persist", env);
    await session!.sendText("/loop 1m say hello");
    await session!.waitForReplyAndTurnEnd("RESUME_LOOP_REPLY_1", 10_000);
    await session!.sendText("/quit");
    expect(await session!.waitForSessionEnd(5_000)).toBe(true);
    await session!.kill();
    const id = onlySessionId(join(first.root, "home"));
    const resumed = await launchLoopTerminal("persist", env, { root: first.root, id });
    await session!.sendText("/loop");
    await session!.waitForText(/1 +every 1m +(?:next|running)/, 5_000);
    await session!.waitForReplyAndTurnEnd("RESUME_LOOP_REPLY_2", 10_000);
    await session!.sendText("/loop remove 1");
    await session!.waitForText("Removed loop 1.", 5_000);
    expect(readFileSync(first.stderrPath, "utf8")).toBe("");
    expect(readFileSync(resumed.stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  for (const window of ["before queue admission", "during an open turn"] as const) {
    test(`loop skips the reserved occurrence after a crash ${window}`, async () => {
      const held = heldFakeGatewayFinalText();
      let requests = 0;
      gateway = startDynamicFakeGateway(() => {
        if (++requests === 1) return held.response;
        return fakeGatewayFinalText("AFTER_LOOP_CRASH");
      });
      try {
        const env = { FX_TEST_LOOP_INTERVAL_MS: "5000" };
        const first = await launchLoopTerminal("crash", env);
        await session!.sendText("/loop 1m say LOOP_CRASH_TEST");
        held.send("PARTIAL_LOOP_REPLY");
        await session!.waitForText("PARTIAL_LOOP_REPLY", 10_000);
        const home = join(first.root, "home");
        const id = onlySessionId(home);
        const path = join(sessionDir(home, id), "log.jsonl");
        const snapshot = JSON.parse(readFileSync(join(sessionDir(home, id), "loops.json"), "utf8"));
        expect(snapshot.loops[0]).toMatchObject({ id: 1, runs: 1, state: "running" });
        process.kill(session!.processPid(), "SIGKILL");
        expect(await session!.waitForSessionEnd(5_000)).toBe(true);
        await session!.kill();
        const log = readFileSync(path, "utf8");
        const lines = parseCompleteJsonlLines<{ kind: string }>(log);
        const turn = lines.findIndex((line) => line.kind === "turn_started");
        expect(turn).toBeGreaterThan(0);
        expect(lines.some((line) => line.kind === "turn_committed" || line.kind === "input_accepted")).toBe(false);
        if (window === "before queue admission") {
          // Recreate the earlier durable boundary: same reserved slot, but
          // no turn lines. Keep the original framed header and settings.
          writeFileSync(path, log.split("\n").slice(0, turn).join("\n") + "\n");
        }

        const resumed = await launchLoopTerminal("crash", env, { root: first.root, id });
        await session!.waitForText("Loop 1 may have started before fx exited.", 5_000);
        await session!.sendText("/loop");
        await session!.waitForText(/1 +every 1m +next in .*runs 1/, 5_000);
        if (window === "before queue admission") expect(requests).toBe(1);
        await waitForCount("loop 1 · every 1m · say LOOP_CRASH_TEST", 1, 10_000);
        await session!.waitForReplyAndTurnEnd("AFTER_LOOP_CRASH", 5_000);
        await session!.sendText("/loop remove 1");
        await session!.waitForText("Removed loop 1.", 5_000);
        expect(parseCompleteJsonlLines<{ kind: string }>(readFileSync(path, "utf8")).some((line) => line.kind === "input_accepted")).toBe(false);
        expect(readFileSync(resumed.stderrPath, "utf8")).toBe("");
      } finally {
        held.dispose();
      }
    }, TIMEOUT);
  }

  test("loop waits for explicit resume in a different workspace", async () => {
    let requests = 0;
    gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(`WORKSPACE_LOOP_REPLY_${++requests}`));
    const first = await launchLoopTerminal("workspace");
    await session!.sendText("/loop 1h say hello");
    await session!.waitForReplyAndTurnEnd("WORKSPACE_LOOP_REPLY_1", 10_000);
    await session!.sendText("/quit");
    expect(await session!.waitForSessionEnd(5_000)).toBe(true);
    await session!.kill();
    const id = onlySessionId(join(first.root, "home"));
    const resumed = await launchLoopTerminal("workspace", {}, { root: first.root, id, workspace: "other-workspace" });
    await session!.sendText("/loop");
    await session!.waitForText(/1 +every 1h +on hold in this workspace/, 5_000);
    await session!.sendText("/loop resume all");
    await session!.waitForText("No paused loops.", 5_000);
    expect(requests).toBe(1);
    await session!.sendText("/loop resume 1");
    await session!.waitForReplyAndTurnEnd("WORKSPACE_LOOP_REPLY_2", 10_000);
    expect(readFileSync(resumed.stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test(
    "loop arms, lists, and removes",
    async () => {
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("LOOP_REPLY"));
      const { stderrPath } = await launchLoopTerminal("arm");

      await session!.sendText("/loop");
      await session!.waitForText("No active loops. Start one with /loop <interval> <prompt>.", 5_000);
      // Enter with the menu open after "/loop " lists loops; it does not
      // submit the highlighted interval, which still needs a prompt.
      await session!.sendLiteral("/loop ");
      await session!.waitForText(/10m +run a prompt now, then every 10 minutes/, 5_000);
      await session!.sendKeys("Enter");
      await waitForCount("No active loops. Start one with /loop <interval> <prompt>.", 2, 5_000);
      expect(await session!.captureFullScrollback()).not.toContain("Usage: /loop <interval> <prompt>");
      await session!.sendText("/loop 1h say LOOP_OK");
      await session!.waitForText("Loop 1 runs now, then every 1h until you remove it: say LOOP_OK", 5_000);
      // The first run starts right away, not one interval later.
      await waitForCount("loop 1 · every 1h · say LOOP_OK", 1, 5_000);
      await waitForCount("LOOP_REPLY", 1, 10_000);
      await session!.waitForComposer(5_000);
      // The footer counts the loops the agent on screen holds.
      await session!.waitForText(/gpt-5 · 1 loop\s*$/m, 5_000);
      await session!.sendText("/loop");
      await session!.waitForText(/1 +every 1h +next in \d+m +runs 1 +failures 0\/3 +say LOOP_OK/, 5_000);
      await session!.sendText("/loop 2h second");
      await waitForCount("LOOP_REPLY", 2, 10_000);
      await session!.waitForComposer(5_000);
      await session!.waitForText(/gpt-5 · 2 loops\s*$/m, 5_000);
      await session!.sendText("/loop remove 1");
      await session!.waitForText("Removed loop 1.", 5_000);
      await session!.waitForText(/gpt-5 · 1 loop\s*$/m, 5_000);
      await session!.sendText("/loop remove 1");
      await session!.waitForText("No loop 1. /loop lists active loops.", 5_000);
      await session!.sendText("/loop remove all");
      await session!.waitForText("Removed loop 2.", 5_000);
      await session!.waitForText(/gpt-5\s*$/m, 5_000);
      await session!.sendText("/loop 30s ping");
      await session!.waitForText("30s is shorter than the 1m minimum.", 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  /// How many times `text` appears in the whole scrollback.
  async function countInScrollback(text: string): Promise<number> {
    return (await session!.captureFullScrollback()).split(text).length - 1;
  }

  /// Polls until `text` appears at least `count` times in the scrollback.
  async function waitForCount(text: string, count: number, timeoutMs: number): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    while (await countInScrollback(text) < count) {
      if (Date.now() > deadline) throw new Error(`expected ${count}x ${JSON.stringify(text)}, saw ${await countInScrollback(text)}`);
      await Bun.sleep(100);
    }
  }

  test(
    "loop runs its prompt on the interval as a marked run",
    async () => {
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("LOOP_OK"));
      const { stderrPath } = await launchLoopTerminal("run", { FX_TEST_LOOP_INTERVAL_MS: "500" });

      await session!.sendText("/loop 1m say LOOP_OK");
      await session!.waitForText("Loop 1 runs now, then every 1m", 5_000);
      // A draft in the composer does not hold a run back, and survives it.
      await session!.sendLiteral("draft stays");
      await waitForCount("loop 1 · every 1m · say LOOP_OK", 2, 10_000);
      await waitForCount("LOOP_OK", 4, 10_000);
      expect(await session!.capturePane()).toContain("draft stays");

      await session!.sendKeys("C-u");
      await session!.sendText("/loop remove 1");
      await session!.waitForText("Removed loop 1.", 5_000);

      // A builtin command in a loop prompt is text for the model, never run.
      await session!.sendText("/loop 1m /status");
      await waitForCount("loop 2 · every 1m · /status", 1, 10_000);
      await session!.waitForComposer(5_000);
      expect(showsStatusPanel((await session!.capturePane()).split("\n"))).toBe(false);
      await session!.sendText("/loop remove all");
      await session!.waitForText("Removed loop 2.", 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "loop waits for a running turn and runs once",
    async () => {
      const held = heldFakeGatewayFinalText();
      let first = true;
      gateway = startDynamicFakeGateway(() => {
        if (!first) return fakeGatewayFinalText("ONCE_DONE");
        first = false;
        return held.response;
      });
      await launchLoopTerminal("busy", { FX_TEST_LOOP_INTERVAL_MS: "300" });

      await session!.sendText("/loop 1m say ONCE");
      await waitForCount("loop 1 · every 1m · say ONCE", 1, 10_000);
      // Four intervals pass while the first run's turn is still going.
      await Bun.sleep(1_200);
      expect(await countInScrollback("loop 1 · every 1m · say ONCE")).toBe(1);
      held.release("FIRST_DONE");
      await session!.waitForText("FIRST_DONE", 5_000);
      // The missed intervals collapse into one run, not a burst.
      await waitForCount("loop 1 · every 1m · say ONCE", 2, 5_000);
      expect(await countInScrollback("loop 1 · every 1m · say ONCE")).toBe(2);
      await session!.sendText("/loop remove 1");
      await session!.waitForText("Removed loop 1.", 5_000);
    },
    TIMEOUT,
  );

  test(
    "loop holds while a rejected run waits for the user, then carries on",
    async () => {
      // A rejected request (HTTP 400) does not end the turn: fx asks the user
      // to act, so the loop holds at one run instead of counting failures.
      let failing = true;
      gateway = startDynamicFakeGateway(() =>
        failing ? new Response("bad request", { status: 400 }) : fakeGatewayFinalText("BACK"));
      await launchLoopTerminal("held", { FX_TEST_LOOP_INTERVAL_MS: "300" });

      await session!.sendText("/loop 1m ping");
      await session!.waitForText("The provider rejected this request", 10_000);
      await Bun.sleep(1_500);
      expect(await countInScrollback("loop 1 · every 1m · ping")).toBe(1);
      await session!.sendText("/loop resume 1");
      await session!.waitForText("Loop 1 is not paused.", 5_000);

      failing = false;
      await session!.sendText("hello");
      await waitForCount("BACK", 1, 10_000);
      await waitForCount("loop 1 · every 1m · ping", 2, 10_000);
      await session!.sendText("/loop remove 1");
      await session!.waitForText("Removed loop 1.", 5_000);
    },
    TIMEOUT,
  );

  test(
    "loop menu offers intervals, then pause and remove with each loop",
    async () => {
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("MENU_REPLY"));
      const { stderrPath } = await launchLoopTerminal("menu");

      // With no loops, the menu offers only ways to start one.
      await session!.sendLiteral("/loop ");
      await session!.waitForText(/1h +run a prompt now, then every hour/, 5_000);
      expect(await session!.capturePane()).not.toContain("delete a loop, or all of them");
      await session!.sendKeys("C-u");

      await session!.sendText("/loop 1h say MENU");
      await waitForCount("MENU_REPLY", 1, 10_000);
      await session!.waitForComposer(5_000);

      // A live loop adds pause and remove; nothing is paused, so resume stays hidden.
      await session!.sendLiteral("/loop ");
      await session!.waitForText(/pause +pause a loop, or all of them/, 5_000);
      await session!.waitForText(/remove +delete a loop, or all of them/, 5_000);
      expect(await session!.capturePane()).not.toContain("restart a paused loop");
      // Choosing remove types a space and lists the loops it can delete.
      await session!.sendLiteral("rem");
      await session!.sendKeys("Tab");
      await session!.waitForText(/remove 1 +every 1h · say MENU/, 5_000);
      await session!.waitForText(/remove all +delete every loop/, 5_000);
      await session!.sendLiteral("1");
      await session!.sendKeys("Enter");
      await session!.waitForText("Removed loop 1.", 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "loop pause keeps the loop until resume runs it again",
    async () => {
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("PAUSE_REPLY"));
      const { stderrPath } = await launchLoopTerminal("pause", { FX_TEST_LOOP_INTERVAL_MS: "300" });

      await session!.sendText("/loop 1m say PAUSE");
      await waitForCount("PAUSE_REPLY", 1, 10_000);
      await session!.sendText("/loop pause 1");
      await session!.waitForText("Paused loop 1. /loop resume 1 restarts it.", 5_000);
      await session!.waitForComposer(5_000);
      const runsWhenPaused = await countInScrollback("loop 1 · every 1m · say PAUSE");
      // Several intervals pass and no run starts, but the loop stays listed and counted.
      await Bun.sleep(1_200);
      expect(await countInScrollback("loop 1 · every 1m · say PAUSE")).toBe(runsWhenPaused);
      await session!.sendText("/loop");
      await session!.waitForText(/1 +every 1m +paused by you · \/loop resume 1/, 5_000);
      await session!.waitForText(/gpt-5 · 1 loop\s*$/m, 5_000);

      await session!.sendText("/loop resume 1");
      await session!.waitForText("Resumed loop 1. It runs now, then every 1m.", 5_000);
      await waitForCount("loop 1 · every 1m · say PAUSE", runsWhenPaused + 1, 10_000);
      await session!.sendText("/loop remove all");
      await session!.waitForText("Removed loop 1.", 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );

  test(
    "clear opens a new conversation without moving its loops",
    async () => {
      gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("CLEAR_REPLY"));
      const { root, stderrPath } = await launchLoopTerminal("clear");

      await session!.sendText("/loop 1h first");
      await session!.waitForText("Loop 1 runs now, then every 1h", 5_000);
      await waitForCount("CLEAR_REPLY", 1, 10_000);
      await session!.waitForComposer(5_000);
      await session!.sendText("/loop 2h second");
      await session!.waitForText("Loop 2 runs now, then every 2h", 5_000);
      await waitForCount("CLEAR_REPLY", 2, 10_000);
      await session!.waitForComposer(5_000);
      const id = onlySessionId(join(root, "home"));
      await session!.sendText("/clear");
      await session!.waitForComposer(5_000);
      await session!.sendText("/loop");
      await session!.waitForText("No active loops.", 5_000);
      await session!.sendText("/quit");
      expect(await session!.waitForSessionEnd(5_000)).toBe(true);
      await session!.kill();
      const resumed = await launchLoopTerminal("clear", {}, { root, id });
      await session!.sendText("/loop");
      await session!.waitForText(/1 +every 1h +next.*first/, 5_000);
      await session!.waitForText(/2 +every 2h +next.*second/, 5_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readFileSync(resumed.stderrPath, "utf8")).toBe("");
    },
    TIMEOUT,
  );
});
