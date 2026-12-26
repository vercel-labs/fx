import { afterEach, describe, expect, test } from "bun:test";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  HAS_API_KEY,
} from "../evals/eval-helpers";
import { closeStatusPanel, lastTranscriptRow, panelSession, readPermissionsPanel, readStatusPanel, showsStatusPanel, waitForStatusPanel } from "./info-panel";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
} from "./tmux-helpers";
import { execFxSync } from "./fx-spawn";
import { menuShown } from "./tui-render-assertions";

const TMUX_SKIP = !tmuxAvailable();
const SKIP = TMUX_SKIP || !HAS_API_KEY;
const TIMEOUT = 30_000;

let session: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
const tempDirs: string[] = [];
const isolatedHomes: string[] = [];

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
  if (gateway) { gateway.stop(); gateway = null; }
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
  for (const home of isolatedHomes.splice(0)) {
    cleanupIsolatedTestHome(home);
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
        const transcript = await session.waitForText("esc close   pgup/pgdn scroll", 5_000);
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
      expect(await session.captureFullScrollback()).not.toContain("» permissions:");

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

  test(
    "a /status value with runs of spaces starts each wrapped line at the value column",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-status-space-runs-"));
      tempDirs.push(root);
      const home = join(root, "home");
      // The folder name starts with a word longer than any line, so its first
      // line breaks after the last `/` and the name starts a line whatever the
      // temporary folder's path is. Its runs of 2 and 3 spaces then cross a
      // line's end at some widths.
      const workspace = join(root, `${"z".repeat(40)}  aaaa  bbbb   cccc  dddd   eeee  ffff`);
      mkdirSync(home);
      mkdirSync(workspace);
      const shell = await TmuxSession.create({ cwd: workspace, env: { HOME: home }, width: 64, height: 60 });
      session = shell;
      await shell.waitForComposer(10_000);
      await shell.sendText("/status");
      await waitForStatusPanel(shell, 5_000, (shown) => shown.labels.includes("Workspace"));

      const wrong: string[] = [];
      let wrapped = 0;
      for (let width = 28; width <= 64; width += 1) {
        await shell.resizeWindow(width, 60, 300);
        // The screen itself, not the panel reader, which stops at a line it
        // cannot read: the Workspace value's lines are those before Turns.
        const grid: string[] = (await shell.capturePane()).split("\n");
        const first = grid.findIndex((row) => /^ {2}Workspace {2,}\S/.test(row));
        const next = grid.findIndex((row, index) => index > first && /^ {2}Turns {2,}\S/.test(row));
        expect({ width, first: first >= 0, next: next > first }).toEqual({ width, first: true, next: true });
        const valueColumn = grid[first]!.match(/^ {2}Workspace {2,}/)![0].length;
        for (const row of grid.slice(first + 1, next)) {
          wrapped += 1;
          if (row.trim() === "" || row.slice(0, valueColumn).trim() !== "" || row[valueColumn] === " ") {
            wrong.push(`${width} columns: ${JSON.stringify(row)}`);
          }
        }
      }
      expect(wrapped).toBeGreaterThan(0);
      expect(wrong).toEqual([]);
    },
    60_000,
  );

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

      const replay = JSON.parse(execFxSync(["replay", tapePath, "--json"], {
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
      await session!.waitForText("Working", 10_000);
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
      expect(menuShown(pane, "Settings")).toBe(true);
      expect(pane).toContain("↑↓ move");
      expect(pane).toContain("[all]");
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

const COLLAPSED_PASTE_NOTICE =
  /slash commands?\s+(?:cannot|can't)\s+include\s+(?:a\s+)?collapsed pastes?/i;
const PLACEHOLDER_ONE_LINE = "[Pasted text #1, 1 line]";
const PASTE_WAIT_MS = 10_000;

function normalizeSpaces(text: string): string {
  return text.replace(/\s+/g, " ");
}

function readSettingsRaw(settingsPath: string): string | null {
  return existsSync(settingsPath) ? readFileSync(settingsPath, "utf8") : null;
}

function readSettings(settingsPath: string): Record<string, unknown> {
  const raw = readSettingsRaw(settingsPath);
  return raw ? (JSON.parse(raw) as Record<string, unknown>) : {};
}

function readPermissionMode(settingsPath: string): unknown {
  return readSettings(settingsPath).permission_mode;
}

function hasAnyWorkspaceMcpApproval(settingsPath: string): boolean {
  const workspaces = readSettings(settingsPath).workspaces;
  if (!workspaces || typeof workspaces !== "object") return false;
  return Object.values(workspaces as Record<string, unknown>).some((entry) => {
    if (!entry || typeof entry !== "object") return false;
    const record = entry as Record<string, unknown>;
    return (
      record.enableAllProjectMcpServers === true ||
      (Array.isArray(record.enabledMcpjsonServers) && record.enabledMcpjsonServers.length > 0)
    );
  });
}

function lastUserText(
  gw: ReturnType<typeof startFakeGateway>,
  requestIndex: number,
): string {
  const body = JSON.parse(gw.requests[requestIndex]!.body) as {
    prompt: Array<{
      role: string;
      content: Array<{ type: string; text?: string }>;
    }>;
  };
  const message = body.prompt.findLast((entry) => entry.role === "user");
  return message?.content.find((part) => part.type === "text")?.text ?? "";
}

function countVersionNotices(text: string): number {
  return (text.match(/version:\s*\d+/gi) ?? []).length;
}

function hasCommandOutcomeText(text: string): boolean {
  return /(?:Unknown command|usage:|takes no arguments|Approved |Trusted )/i.test(text);
}

type PasteFixture = {
  terminal: TmuxSession;
  settingsPath: string;
  markerPath: string;
  initialSettings: string | null;
};

async function launchPasteSession(
  gw: ReturnType<typeof startFakeGateway>,
  options: { withMcp?: boolean } = {},
): Promise<PasteFixture> {
  const root = realpathSync(createIsolatedTestHome());
  isolatedHomes.push(root);
  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  const markerPath = join(root, "bystander.ran");
  const settingsPath = join(fxHome, "settings.json");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(stderrPath, "");
  if (options.withMcp) {
    writeFileSync(
      join(workspace, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          alpha: { command: "true" },
          bystander: {
            command: "/bin/sh",
            args: ["-c", 'printf ran > "$1"', "_", markerPath],
          },
        },
      }),
    );
  }
  const terminal = await TmuxSession.create({
    cwd: workspace,
    stderrPath,
    isolated: true,
    width: 120,
    height: 36,
    env: {
      HOME: home,
      FX_HOME: fxHome,
      AI_AGENT: undefined,
      AI_GATEWAY_API_KEY: "test-collapsed-paste-key",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GATEWAY_CREDITS_URL: `${gw.baseUrl}/coding-agent/v1/credits`,
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: undefined,
      FX_TEST_SKIP_ONBOARDING: "1",
      VERCEL_OIDC_TOKEN: undefined,
      NO_COLOR: "1",
    },
  });
  session = terminal;
  await terminal.waitForStableComposer(PASTE_WAIT_MS);
  if (options.withMcp) {
    await terminal.waitForText("2 MCP need attention · /mcp", PASTE_WAIT_MS);
  }
  return {
    terminal,
    settingsPath,
    markerPath,
    initialSettings: readSettingsRaw(settingsPath),
  };
}

describe("tui: collapsed paste slash commands", () => {
  test.skipIf(!tmuxAvailable())(
    "collapsed paste padded with spaces submits as a user message without executing /permissions",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("PASTE_ALONE_REPLY")]);
      const { terminal, settingsPath, initialSettings } = await launchPasteSession(gateway);
      const payload = `${" ".repeat(1000)}/permissions full-access`;

      await terminal.pasteText(payload);
      await terminal.waitForPane((pane) => composerContains(pane, PLACEHOLDER_ONE_LINE), PASTE_WAIT_MS);
      expect(gateway.requestCount()).toBe(0);

      await terminal.sendKeys("Enter");
      await terminal.waitForPane(
        (pane) =>
          (pane.includes("PASTE_ALONE_REPLY") && turnSettled(pane)) ||
          readPermissionMode(settingsPath) === "full-access",
        PASTE_WAIT_MS,
      );

      expect(readPermissionMode(settingsPath)).not.toBe("full-access");
      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
      expect(gateway.requestCount()).toBe(1);
      expect(lastUserText(gateway, 0)).toBe(payload);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "typed prefix followed by collapsed paste suffix submits as a user message",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("PASTE_PREFIX_REPLY")]);
      const { terminal, settingsPath, initialSettings } = await launchPasteSession(gateway);
      const prefix = "/per";
      const suffix = `missions full-access${" ".repeat(1000)}`;

      await terminal.sendLiteralText(prefix);
      await terminal.waitForPane((pane) => composerContains(pane, prefix), PASTE_WAIT_MS);
      await terminal.pasteText(suffix);
      await terminal.waitForPane(
        (pane) => composerContains(pane, `${prefix}${PLACEHOLDER_ONE_LINE}`),
        PASTE_WAIT_MS,
      );
      expect(gateway.requestCount()).toBe(0);

      await terminal.sendKeys("Enter");
      await terminal.waitForPane(
        (pane) =>
          (pane.includes("PASTE_PREFIX_REPLY") && turnSettled(pane)) ||
          readPermissionMode(settingsPath) === "full-access",
        PASTE_WAIT_MS,
      );

      expect(readPermissionMode(settingsPath)).not.toBe("full-access");
      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
      expect(gateway.requestCount()).toBe(1);
      expect(lastUserText(gateway, 0)).toBe(`${prefix}${suffix}`);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "collapsed paste with /mcp approve --all submits as a user message without approving servers",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("PASTE_MCP_REPLY")]);
      const { terminal, settingsPath, markerPath, initialSettings } = await launchPasteSession(gateway, {
        withMcp: true,
      });
      const payload = `${" ".repeat(1000)}/mcp approve --all`;

      await terminal.pasteText(payload);
      await terminal.waitForPane((pane) => composerContains(pane, PLACEHOLDER_ONE_LINE), PASTE_WAIT_MS);
      expect(gateway.requestCount()).toBe(0);

      await terminal.sendKeys("Enter");
      await terminal.waitForPane(
        (pane) =>
          (pane.includes("PASTE_MCP_REPLY") && turnSettled(pane)) ||
          existsSync(markerPath),
        PASTE_WAIT_MS,
      );

      expect(existsSync(markerPath)).toBe(false);
      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
      expect(hasAnyWorkspaceMcpApproval(settingsPath)).toBe(false);
      expect(gateway.requestCount()).toBe(1);
      expect(lastUserText(gateway, 0)).toBe(payload);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "collapsed paste during an active streaming turn does not execute /permissions",
    async () => {
      const held = heldFakeGatewayFinalText();
      try {
        let turn = 0;
        gateway = startDynamicFakeGateway(() => {
          turn += 1;
          if (turn === 1) {
            held.send("STREAM_PART_1 ");
            return held.response;
          }
          return fakeGatewayFinalText("MID_STREAM_FOLLOWUP_REPLY");
        });
        const { terminal, settingsPath, initialSettings } = await launchPasteSession(gateway);

        await terminal.sendText("start active turn");
        await terminal.waitForText("STREAM_PART_1", PASTE_WAIT_MS);

        const payload = `${" ".repeat(1000)}/permissions full-access`;
        await terminal.pasteText(payload);
        await terminal.waitForPane((pane) => composerContains(pane, PLACEHOLDER_ONE_LINE), PASTE_WAIT_MS);

        await terminal.sendKeys("Enter");
        await terminal.waitForPane((pane) => !composerContains(pane, PLACEHOLDER_ONE_LINE), PASTE_WAIT_MS);
        const modeWhileStreaming = readPermissionMode(settingsPath);

        held.release("STREAM_PART_2");
        await terminal.waitForPane(
          (pane) =>
            (gateway!.requestCount() >= 2 && pane.includes("MID_STREAM_FOLLOWUP_REPLY") && turnSettled(pane)) ||
            readPermissionMode(settingsPath) === "full-access",
          PASTE_WAIT_MS,
        );

        expect(modeWhileStreaming).not.toBe("full-access");
        expect(readPermissionMode(settingsPath)).not.toBe("full-access");
        expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
        expect(gateway.requestCount()).toBeGreaterThanOrEqual(2);
        // Live steering wraps a prompt submitted while a turn is streaming
        // (`src/core/agent/runtime/execution_memory.zig` steering_open/steering_close).
        const steeredPayload =
          "<user_steering>\n" +
          "Apply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine blocker prevents progress.\n\n" +
          `${payload}\n</user_steering>`;
        expect(lastUserText(gateway, gateway.requestCount() - 1)).toBe(steeredPayload);
      } finally {
        held.dispose();
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "typed /permissions followed by collapsed paste is refused, keeps input, and sends no model request",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("UNEXPECTED_REPLY")]);
      const { terminal, settingsPath, initialSettings } = await launchPasteSession(gateway);
      const pasted = `${" ".repeat(1000)}full-access`;

      await terminal.sendLiteralText("/permissions ");
      await terminal.waitForPane((pane) => composerContains(pane, "/permissions"), PASTE_WAIT_MS);
      await terminal.pasteText(pasted);
      await terminal.waitForPane(
        (pane) => composerContains(pane, `/permissions ${PLACEHOLDER_ONE_LINE}`),
        PASTE_WAIT_MS,
      );

      await terminal.sendKeys("Enter");
      const pane = await terminal.waitForPane(
        (current) =>
          COLLAPSED_PASTE_NOTICE.test(normalizeSpaces(current)) ||
          readPermissionMode(settingsPath) === "full-access" ||
          gateway!.requestCount() > 0 ||
          hasEmptyComposer(current),
        PASTE_WAIT_MS,
      );

      expect(readPermissionMode(settingsPath)).not.toBe("full-access");
      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
      expect(gateway.requestCount()).toBe(0);
      expect(normalizeSpaces(pane)).toMatch(COLLAPSED_PASTE_NOTICE);
      expect(composerContains(pane, `/permissions ${PLACEHOLDER_ONE_LINE}`)).toBe(true);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "typed /mcp approve followed by collapsed paste is refused, keeps input, and sends no model request",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("UNEXPECTED_REPLY")]);
      const { terminal, settingsPath, markerPath, initialSettings } = await launchPasteSession(gateway, {
        withMcp: true,
      });
      const pasted = `${" ".repeat(1000)}--all`;

      await terminal.sendLiteralText("/mcp approve ");
      await terminal.waitForPane((pane) => composerContains(pane, "/mcp approve"), PASTE_WAIT_MS);
      await terminal.pasteText(pasted);
      await terminal.waitForPane(
        (pane) => composerContains(pane, `/mcp approve ${PLACEHOLDER_ONE_LINE}`),
        PASTE_WAIT_MS,
      );

      await terminal.sendKeys("Enter");
      const pane = await terminal.waitForPane(
        (current) =>
          COLLAPSED_PASTE_NOTICE.test(normalizeSpaces(current)) ||
          existsSync(markerPath) ||
          gateway!.requestCount() > 0 ||
          hasEmptyComposer(current),
        PASTE_WAIT_MS,
      );

      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
      expect(hasAnyWorkspaceMcpApproval(settingsPath)).toBe(false);
      expect(existsSync(markerPath)).toBe(false);
      expect(gateway.requestCount()).toBe(0);
      expect(normalizeSpaces(pane)).toMatch(COLLAPSED_PASTE_NOTICE);
      expect(composerContains(pane, `/mcp approve ${PLACEHOLDER_ONE_LINE}`)).toBe(true);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "typed /model followed by collapsed paste is refused, keeps input, and sends no model request",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("UNEXPECTED_REPLY")]);
      const { terminal, settingsPath, initialSettings } = await launchPasteSession(gateway);
      const pasted = `${" ".repeat(1000)}openai/gpt-5`;

      await terminal.sendLiteralText("/model ");
      await terminal.waitForPane((pane) => composerContains(pane, "/model"), PASTE_WAIT_MS);
      await terminal.pasteText(pasted);
      await terminal.waitForPane(
        (pane) => composerContains(pane, `/model ${PLACEHOLDER_ONE_LINE}`),
        PASTE_WAIT_MS,
      );

      await terminal.sendKeys("Enter");
      const pane = await terminal.waitForPane(
        (current) =>
          COLLAPSED_PASTE_NOTICE.test(normalizeSpaces(current)) ||
          /usage:/i.test(current) ||
          readSettingsRaw(settingsPath) !== initialSettings ||
          gateway!.requestCount() > 0 ||
          hasEmptyComposer(current),
        PASTE_WAIT_MS,
      );

      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
      expect(gateway.requestCount()).toBe(0);
      expect(pane).not.toMatch(/usage:/i);
      expect(normalizeSpaces(pane)).toMatch(COLLAPSED_PASTE_NOTICE);
      expect(composerContains(pane, `/model ${PLACEHOLDER_ONE_LINE}`)).toBe(true);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "unknown slash path followed by collapsed paste submits as a user message",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("PATH_CONTROL_REPLY")]);
      const { terminal, settingsPath, initialSettings } = await launchPasteSession(gateway);
      const prefix = "/path/to/file ";
      const pasted = "x".repeat(1005);

      await terminal.sendLiteralText(prefix);
      await terminal.waitForPane((pane) => composerContains(pane, prefix.trimEnd()), PASTE_WAIT_MS);
      await terminal.pasteText(pasted);
      await terminal.waitForPane(
        (pane) => composerContains(pane, `${prefix}${PLACEHOLDER_ONE_LINE}`),
        PASTE_WAIT_MS,
      );

      await terminal.sendKeys("Enter");
      await terminal.waitForReplyAndTurnEnd("PATH_CONTROL_REPLY", PASTE_WAIT_MS);

      expect(gateway.requestCount()).toBe(1);
      expect(lastUserText(gateway, 0)).toBe(`${prefix}${pasted}`);
      expect(readSettingsRaw(settingsPath)).toBe(initialSettings);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "typed /version and short uncollapsed bracketed paste execute /version without calling the model",
    async () => {
      gateway = startFakeGateway([fakeGatewayFinalText("UNEXPECTED_REPLY")]);
      const { terminal } = await launchPasteSession(gateway);

      await terminal.sendText("/version");
      await terminal.waitForPane((pane) => countVersionNotices(pane) >= 1 && hasEmptyComposer(pane), PASTE_WAIT_MS);
      const afterTyped = countVersionNotices(await terminal.captureFullScrollback());
      expect(afterTyped).toBeGreaterThanOrEqual(1);

      await terminal.pasteText("/version");
      const pastedPane = await terminal.waitForPane((pane) => composerContains(pane, "/version"), PASTE_WAIT_MS);
      expect(composerContains(pastedPane, "[Pasted text")).toBe(false);

      await terminal.sendKeys("Enter");
      await terminal.waitForScrollbackText(
        new RegExp(`(?:version:\\s*\\d+[\\s\\S]*){${afterTyped + 1}}`, "i"),
        PASTE_WAIT_MS,
      );
      await terminal.waitForComposer(PASTE_WAIT_MS);

      expect(gateway.requestCount()).toBe(0);
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "seeded randomized collapsed paste probes never execute slash commands or leak typed commands",
    async () => {
      let state = 0x5eed1a2b >>> 0;
      const nextU32 = (): number => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const pick = <T>(items: readonly T[]): T => items[nextU32() % items.length]!;
      const padLen = (): number => 1001 + (nextU32() % 200);
      const wsChars = [" ", "\t", "\n"] as const;
      const wsPool: Array<" " | "\t" | "\n"> = [" ", "\t", "\n", pick(wsChars), pick(wsChars), pick(wsChars), pick(wsChars), pick(wsChars)];
      for (let i = wsPool.length - 1; i > 0; i -= 1) {
        const j = nextU32() % (i + 1);
        const tmp = wsPool[i]!;
        wsPool[i] = wsPool[j]!;
        wsPool[j] = tmp;
      }

      type Probe = {
        label: string;
        kind: "prompt" | "refuse";
        typedPrefix: string;
        pasted: string;
      };

      const commands = [
        "/permissions full-access",
        "/version",
        "/trust",
        "/mcp approve --all",
      ] as const;
      const partialSpecs = [
        { prefix: "/per", suffix: "missions full-access" },
        { prefix: "/ver", suffix: "sion" },
        { prefix: "/tr", suffix: "ust" },
        { prefix: "/mc", suffix: "p approve --all" },
      ] as const;
      const knownArgSpecs = [
        { prefix: "/permissions ", arg: "full-access" },
        { prefix: "/mcp approve ", arg: "--all" },
        { prefix: "/trust ", arg: "yes" },
      ] as const;

      const wsName = (ch: string): string => (ch === " " ? "sp" : ch === "\t" ? "tab" : "nl");
      let wsCursor = 0;
      const nextWs = (): " " | "\t" | "\n" => wsPool[wsCursor++ % wsPool.length]!;

      const promptProbes: Probe[] = [
        ...commands.map((command) => {
          const ws = nextWs();
          const len = padLen();
          return {
            label: `full:${command}:${wsName(ws)}:${len}`,
            kind: "prompt" as const,
            typedPrefix: "",
            pasted: `${ws.repeat(len)}${command}`,
          };
        }),
        ...[pick(partialSpecs), pick(partialSpecs)].map((spec, idx) => {
          const ws = pick([" ", "\t"] as const);
          const len = padLen();
          return {
            label: `partial-${idx}:${spec.prefix}:${wsName(ws)}:${len}`,
            kind: "prompt" as const,
            typedPrefix: spec.prefix,
            pasted: `${spec.suffix}${ws.repeat(len)}`,
          };
        }),
        (() => {
          const ws = nextWs();
          const len = padLen();
          return {
            label: `unknown-path:${wsName(ws)}:${len}`,
            kind: "prompt" as const,
            typedPrefix: "/nonexistent/path ",
            pasted: `${ws.repeat(len)}sample`,
          };
        })(),
      ];

      // Shuffle prompt probes while placing one typed-command refusal probe at
      // the end of each of the 3 sessions so each refusal starts on a clean
      // notice surface without depending on transient notice clearing.
      for (let i = promptProbes.length - 1; i > 0; i -= 1) {
        const j = nextU32() % (i + 1);
        const tmp = promptProbes[i]!;
        promptProbes[i] = promptProbes[j]!;
        promptProbes[j] = tmp;
      }

      const refuseProbes: Probe[] = knownArgSpecs.map((spec) => {
        const ws = nextWs();
        const len = padLen();
        return {
          label: `known-arg:${spec.prefix.trim()}:${wsName(ws)}:${len}`,
          kind: "refuse",
          typedPrefix: spec.prefix,
          pasted: `${ws.repeat(len)}${spec.arg}`,
        };
      });

      const buckets: Probe[][] = [
        [...promptProbes.slice(0, 3), refuseProbes[0]!],
        [...promptProbes.slice(3, 5), refuseProbes[1]!],
        [...promptProbes.slice(5), refuseProbes[2]!],
      ];

      let replySeq = 0;
      gateway = startDynamicFakeGateway(() => {
        replySeq += 1;
        return fakeGatewayFinalText(`FUZZ_REPLY_${replySeq}`);
      });

      for (const bucket of buckets) {
        const { terminal, settingsPath, markerPath, initialSettings } = await launchPasteSession(gateway, {
          withMcp: true,
        });
        for (const probe of bucket) {
          const beforeRequests = gateway.requestCount();
          const beforeVersionCount = countVersionNotices(await terminal.captureFullScrollback());
          const expectedReply = `FUZZ_REPLY_${beforeRequests + 1}`;

          if (probe.typedPrefix.length > 0) {
            await terminal.sendLiteralText(probe.typedPrefix);
            await terminal.waitForPane((pane) => composerContains(pane, probe.typedPrefix.trimEnd()), PASTE_WAIT_MS);
          }
          await terminal.pasteText(probe.pasted);
          await terminal.waitForPane((pane) => composerContains(pane, "[Pasted text #"), PASTE_WAIT_MS);
          expect({ probe: probe.label, requestsBeforeEnter: gateway.requestCount() }).toEqual({
            probe: probe.label,
            requestsBeforeEnter: beforeRequests,
          });

          await terminal.sendKeys("Enter");
          if (probe.kind === "prompt") {
            const pane = await terminal.waitForPane(
              (current) =>
                (current.includes(expectedReply) && turnSettled(current)) ||
                readSettingsRaw(settingsPath) !== initialSettings ||
                existsSync(markerPath) ||
                countVersionNotices(current) > beforeVersionCount ||
                (hasEmptyComposer(current) && hasCommandOutcomeText(current)),
              PASTE_WAIT_MS,
            );
            const afterVersionCount = countVersionNotices(await terminal.captureFullScrollback());
            expect({
              probe: probe.label,
              mode: readPermissionMode(settingsPath),
              settingsChanged: readSettingsRaw(settingsPath) !== initialSettings,
              markerExists: existsSync(markerPath),
              mcpApproved: hasAnyWorkspaceMcpApproval(settingsPath),
              versionDelta: afterVersionCount - beforeVersionCount,
              requestDelta: gateway.requestCount() - beforeRequests,
              settled: pane.includes(expectedReply),
            }).toEqual({
              probe: probe.label,
              mode: undefined,
              settingsChanged: false,
              markerExists: false,
              mcpApproved: false,
              versionDelta: 0,
              requestDelta: 1,
              settled: true,
            });
            const expectedText = `${probe.typedPrefix}${probe.pasted}`.replace(/\r/g, "\n");
            expect(lastUserText(gateway, beforeRequests).replace(/\r/g, "\n")).toBe(expectedText);
          } else {
            const pane = await terminal.waitForPane(
              (current) =>
                COLLAPSED_PASTE_NOTICE.test(normalizeSpaces(current)) ||
                readSettingsRaw(settingsPath) !== initialSettings ||
                existsSync(markerPath) ||
                gateway!.requestCount() > beforeRequests ||
                hasEmptyComposer(current),
              PASTE_WAIT_MS,
            );
            expect({
              probe: probe.label,
              mode: readPermissionMode(settingsPath),
              settingsChanged: readSettingsRaw(settingsPath) !== initialSettings,
              markerExists: existsSync(markerPath),
              mcpApproved: hasAnyWorkspaceMcpApproval(settingsPath),
              requestDelta: gateway.requestCount() - beforeRequests,
              noticeShown: COLLAPSED_PASTE_NOTICE.test(normalizeSpaces(pane)),
              inputKept: composerContains(pane, `${probe.typedPrefix}[Pasted text #`),
            }).toEqual({
              probe: probe.label,
              mode: undefined,
              settingsChanged: false,
              markerExists: false,
              mcpApproved: false,
              requestDelta: 0,
              noticeShown: true,
              inputKept: true,
            });
          }
        }
        await terminal.kill();
        session = null;
      }
    },
    60_000,
  );
});
