import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { execFileSync, spawnSync } from "node:child_process";
import {
  chmodSync,
  closeSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  HAS_API_KEY,
  makeSkillFixtureRoot,
  runFx,
} from "../evals/eval-helpers";
import {
  expectedBuild,
  HELP_COMMAND_COUNT,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  hasEmptyComposer,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";
import { ignoresFileModes } from "./file-modes";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { waitForCondition } from "./fixtures/shared-helpers";
import { catalogMenuItemCount } from "./tui-render-assertions";
import { execFxSync } from "./fx-spawn";
import { PtySession } from "./pty-session";
import { readWholeStdoutFrames, stdoutFrames } from "./render-lab/tape";

const SKIP = !tmuxAvailable() || !HAS_API_KEY;
const SKIP_TMUX = !tmuxAvailable();
const TIMEOUT = 30_000;
const MODERN_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");

/// Whether `chflags` can make a file immutable here, as macOS can and Linux
/// cannot without root.
function canMakeImmutable(): boolean {
  const probe = mkdtempSync(join(tmpdir(), "fx-e2e-immutable-probe-"));
  try {
    const file = join(probe, "probe");
    writeFileSync(file, "");
    if (spawnSync("chflags", ["uchg", file]).status !== 0) return false;
    spawnSync("chflags", ["nouchg", file]);
    return true;
  } finally {
    spawnSync("chflags", ["-R", "nouchg", probe]);
    rmSync(probe, { recursive: true, force: true });
  }
}

let session: TmuxSession | null = null;

afterEach(async () => {
  if (session) { await session.kill(); session = null; }
});

describe.skipIf(SKIP)("tui: startup and exit", () => {
  test(
    "fx launches and shows prompt",
    async () => {
      session = await TmuxSession.create();
      const pane = await session.waitForComposer(10_000);
      expect(hasEmptyComposer(pane)).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "/help opens the command catalog",
    async () => {
      session = await TmuxSession.create();
      await session.waitForComposer(10_000);
      await session.sendText("/help");
      const pane = await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, 5_000);
      expect(pane).toContain("[All]");
      expect(pane).toContain("tab category");
      expect(pane).toContain("enter open");
      expect(pane).toContain("Run /help for commands");
    },
    TIMEOUT,
  );

  test(
    "/quit exits cleanly",
    async () => {
      session = await TmuxSession.create();
      await session.waitForComposer(10_000);
      await session.sendText("/quit");
      const exited = await session.waitForSessionEnd(5_000);
      expect(exited).toBe(true);
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: fresh-session commands", () => {
  test(
    "statusline hides the workspace identity by default",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-statusline-default-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace-default-hidden");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(join(workspace, ".git"), { recursive: true });
      writeFileSync(join(workspace, ".git", "HEAD"), "ref: refs/heads/default-hidden-branch\n");
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        const pane = await session.waitForComposer(10_000);
        expect(pane).not.toContain("workspace-default-hidden");
        expect(pane).not.toContain("default-hidden-branch");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/help keeps command descriptions close after a wide-to-narrow resize",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-help-columns-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
          },
          stderrPath,
          width: 160,
          height: 40,
        });

        await session.waitForComposer(10_000);
        await session.sendText("/help");
        // Typing "/help" opens the command menu, whose one row puts the
        // description at another column, so wait for the catalog Enter opens.
        const wide = await session.waitForPane(
          (pane) => pane.includes("tab category") && pane.includes("show available slash commands"),
          5_000,
        );
        const wideHelp = wide.split("\n").find(
          (line) => line.includes("/help") && line.includes("show available slash commands"),
        );
        expect(wideHelp).toBeDefined();
        const wideDescriptionColumn = wideHelp!.indexOf("show available slash commands");
        expect(wideDescriptionColumn).toBe(18);

        await session.resizeWindow(60, 40);
        const narrow = await session.waitForPane(
          (pane) => pane.split("\n").some(
            (line) => line.includes("/help") && line.includes("show available"),
          ),
          5_000,
        );
        const narrowHelp = narrow.split("\n").find(
          (line) => line.includes("/help") && line.includes("show available"),
        );
        expect(narrowHelp).toBeDefined();
        expect(narrowHelp!.indexOf("show available")).toBe(wideDescriptionColumn);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "statusline refreshes the working directory and Git branch",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-statusline-")));
      const home = join(root, "home");
      const repository = join(root, "repository");
      const workspace = join(repository, "packages", "status-root");
      const headPath = join(repository, ".git", "HEAD");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(join(repository, ".git"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(headPath, "ref: refs/heads/initial-branch\n");
      writeFileSync(
        join(home, ".fx", "settings.json"),
        `${JSON.stringify({ status_line: { workspace: true }, fast_mode: false })}\n`,
      );
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            // The narrow widths below leave room for this model's label, so
            // the test does not follow the built-in default's name.
            FX_MODEL: "spacexai/grok-4.7",
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        const initial = await session.waitForPane(
          (pane) => pane.includes("status-root") && pane.includes("initial-branch"),
          10_000,
        );
        expect(initial).not.toContain("⚡︎");

        writeFileSync(headPath, "ref: refs/heads/refreshed-branch\n");
        await session.resizeWindow(101, 30);
        await session.waitForPane(
          (pane) => pane.includes("status-root") && pane.includes("refreshed-branch"),
          5_000,
        );

        writeFileSync(headPath, "0123456789abcdef0123456789abcdef01234567\n");
        await session.resizeWindow(100, 30);
        await session.waitForText("detached:0123456789ab", 5_000);

        await session.resizeWindow(50, 30);
        const narrow = await session.waitForPane(
          (pane) => pane.includes("s-root") && pane.includes("detached"),
          5_000,
        );
        expect(narrow).not.toContain("initial-branch");
        expect(session.isAlive()).toBe(true);

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "restore the launch header without retaining prior output",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-fresh-session-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");

      const banner = `𝒇x v${expectedBuild().banner} · Run /help for commands`;

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
          },
          stderrPath,
          width: 120,
          height: 40,
        });

        const initial = await session.waitForText(banner, 10_000);
        expect(initial.split(banner)).toHaveLength(2);

        for (const command of ["/clear", "/reset", "/new"]) {
          await session.sendText("/allowlist");
          await session.waitForText("» allowlist: effective", 5_000);
          await session.sendText(command);
          const pane = await session.waitForPane(
            (value) =>
              value.includes(banner) &&
              !value.includes("» allowlist:") &&
              hasEmptyComposer(value),
            5_000,
          );
          expect(pane.split(banner)).toHaveLength(2);
          expect(session.isAlive()).toBe(true);
        }

        await session.sendText("/clear");
        const repeated = await session.waitForPane(
          (value) => value.includes(banner) && hasEmptyComposer(value),
          5_000,
        );
        expect(repeated.split(banner)).toHaveLength(2);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/new preserves the visible transcript in terminal scrollback",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-new-scrollback-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "session.fxtape");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");
      const banner = `𝒇x v${expectedBuild().banner} · Run /help for commands`;

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_RECORD: tapePath,
            FX_RECORD_INPUT: "1",
            FX_DEBUG_RECORD_SILENT_BANNER: "1",
          },
          stderrPath,
          width: 80,
          height: 18,
        });
        await session.waitForComposer(10_000);
        for (let i = 0; i < 8; i++) {
          await session.sendText("/allowlist");
          await session.waitForComposer(5_000);
        }
        const before = await session.captureFullScrollback();
        const lastNotice = before.slice(before.lastIndexOf("» allowlist:"));
        expect(lastNotice).toContain("» allowlist: effective persistent allow rules: (none)");

        await session.sendText("/new");
        await session.waitForPane(
          (pane) => pane.includes(banner) && !pane.includes("» allowlist:") && hasEmptyComposer(pane),
          5_000,
        );
        const after = await session.captureFullScrollback();
        const priorNotice = after.slice(after.lastIndexOf("» allowlist:"), after.lastIndexOf(banner)).trimEnd();
        expect(priorNotice).toBe(lastNotice.split("\n┃")[0]?.trimEnd());
        expect(priorNotice).not.toContain("Commands 1");
        expect(priorNotice).not.toContain("run /login ·");
        expect(await session.capturePane()).not.toContain("» allowlist:");
        const replay = JSON.parse(execFxSync(["replay", tapePath, "--json"], { encoding: "utf8" }));
        expect(replay.frame_count).toBeGreaterThan(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/new keeps a completed reply in scrollback and starts the next prompt fresh",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-new-reply-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("FIXTURE_REPLY_OK"));
      const banner = `𝒇x v${expectedBuild().banner} · Run /help for commands`;

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            AI_GATEWAY_API_KEY: "new-fixture-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          stderrPath,
          width: 100,
          height: 24,
        });
        await session.waitForComposer(10_000);
        await session.sendText("first fixture prompt");
        await session.waitForReplyAndTurnEnd("FIXTURE_REPLY_OK", 10_000);
        await session.sendText("/new");
        await session.waitForPane((pane) => pane.includes(banner) && hasEmptyComposer(pane), 10_000);
        const history = await session.captureFullScrollback();
        expect(history.lastIndexOf("FIXTURE_REPLY_OK")).toBeLessThan(history.lastIndexOf(banner));
        expect(history).toContain("FIXTURE_REPLY_OK");

        await session.sendText("second fixture prompt");
        await session.waitForText("FIXTURE_REPLY_OK", 10_000);
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("second fixture prompt");
        expect(gateway.requests[1].body).not.toContain("first fixture prompt");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "the agent's programs get the terminal's light or dark mode in COLORFGBG",
    async () => {
      // A pane with no background set answers no background query, so fx
      // does not know the mode and gives the program nothing of its own.
      for (const [background, want] of [["#ffffff", "0;15"], ["#000000", "15;0"], [undefined, "unset"]] as const) {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-colorfgbg-")));
        const home = join(root, "home");
        const stderrPath = join(root, "stderr.log");
        mkdirSync(home, { recursive: true });
        writeFileSync(stderrPath, "");
        // The first request runs the command; the next one ends the turn.
        const gateway = startDynamicFakeGateway(() =>
          gateway.requests.length <= 1
            ? fakeShellRun("colorfgbg-1", "printf 'CFB=%s' \"${COLORFGBG-unset}\"")
            : fakeGatewayFinalText("COLORFGBG_DONE"));
        try {
          session = await TmuxSession.create({
            cwd: root,
            env: {
              HOME: home,
              // fx learns the mode from the terminal, as in the fx app, which sets no COLORFGBG.
              COLORFGBG: undefined,
              FX_THEME: undefined,
              FX_AUTO_UPGRADE: "0",
              FX_PERMISSION_MODE: "full-access",
              AI_GATEWAY_API_KEY: "colorfgbg-fixture-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
            },
            stderrPath,
            width: 100,
            height: 24,
            paneBackground: background,
          });
          await session.waitForComposer(10_000);
          await session.sendText("print the terminal mode");
          await session.waitForReplyAndTurnEnd("COLORFGBG_DONE", 15_000);
          expect(gateway.requests.length).toBeGreaterThanOrEqual(2);
          expect(gateway.requests[1].body).toContain(`CFB=${want}`);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) {
            await session.kill();
            session = null;
          }
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "a quoted prompt after fx is sent as the first message",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-launch-prompt-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("LAUNCH_PROMPT_REPLY"));

      try {
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} "fix the launch prompt fixture"`,
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            AI_GATEWAY_API_KEY: "launch-prompt-fixture-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          stderrPath,
          width: 100,
          height: 24,
        });
        await session.waitForText("LAUNCH_PROMPT_REPLY", 10_000);
        await session.waitForPane((pane) => hasEmptyComposer(pane), 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0].body).toContain("fix the launch prompt fixture");
        const history = await session.captureFullScrollback();
        expect(history.indexOf("fix the launch prompt fixture")).toBeGreaterThanOrEqual(0);
        expect(history.indexOf("fix the launch prompt fixture")).toBeLessThan(
          history.indexOf("LAUNCH_PROMPT_REPLY"),
        );
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx -c with a quoted prompt sends it in the remembered session",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-continue-prompt-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      const gateway = startDynamicFakeGateway((body) =>
        fakeGatewayFinalText(
          body.includes("second launch fixture prompt") ? "SECOND_LAUNCH_REPLY" : "FIRST_LAUNCH_REPLY",
        ),
      );
      const env = {
        HOME: home,
        FX_AUTO_UPGRADE: "0",
        AI_GATEWAY_API_KEY: "continue-prompt-fixture-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      };

      try {
        writeFileSync(stderrPath, "");
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} "first launch fixture prompt"`,
          cwd: root,
          env,
          stderrPath,
          width: 100,
          height: 24,
        });
        await session.waitForText("FIRST_LAUNCH_REPLY", 10_000);
        await session.waitForPane((pane) => hasEmptyComposer(pane), 10_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd()).toBe(true);
        await session.kill();
        session = null;
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} -c "second launch fixture prompt"`,
          cwd: root,
          env,
          stderrPath,
          width: 100,
          height: 24,
        });
        await session.waitForText("SECOND_LAUNCH_REPLY", 10_000);
        await session.waitForPane((pane) => hasEmptyComposer(pane), 10_000);
        expect(gateway.requests).toHaveLength(2);
        // The second request carries the resumed history before the new prompt.
        const second = gateway.requests[1].body;
        expect(second).toContain("first launch fixture prompt");
        expect(second).toContain("second launch fixture prompt");
        expect(second.indexOf("first launch fixture prompt")).toBeLessThan(
          second.indexOf("second launch fixture prompt"),
        );
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/new waits for a resize before moving the old transcript into scrollback",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-new-resize-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      const tapePath = join(root, "resize.fxtape");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");
      const banner = `𝒇x v${expectedBuild().banner} · Run /help for commands`;

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_RECORD: tapePath,
            FX_RECORD_INPUT: "1",
            FX_DEBUG_RECORD_SILENT_BANNER: "1",
          },
          stderrPath,
          width: 80,
          height: 18,
        });
        await session.waitForComposer(10_000);
        // Three local notices, one after another.
        for (const view of ["effective", "workspace", "global"]) {
          await session.sendText(`/allowlist view ${view}`);
          await session.waitForPane((pane) => pane.includes(`» allowlist: ${view} persistent allow rules`), 5_000);
        }
        const before = await session.captureFullScrollback();
        const expectedNotice = before.slice(before.lastIndexOf("» allowlist: effective")).split("\n┃")[0]?.trimEnd();
        expect(expectedNotice).toContain("» allowlist: global persistent allow rules: (none)");
        session.sendLiteralImmediate("/new");
        await session.resizeWindow(78, 18, 0);
        await Bun.sleep(40);
        session.sendKeysImmediate(["Enter"]);

        await session.waitForPane(
          (pane) => pane.includes(banner) && !pane.includes("» allowlist:") && hasEmptyComposer(pane),
          10_000,
        );
        const history = await session.captureFullScrollback();
        const oldNotice = history.slice(history.lastIndexOf("» allowlist: effective"), history.lastIndexOf(banner));
        let lastIndex = -1;
        for (const field of [
          "» allowlist: effective persistent allow rules: (none)",
          "» allowlist: workspace persistent allow rules: (none)",
          "» allowlist: global persistent allow rules: (none)",
        ]) {
          const index = oldNotice.indexOf(field);
          expect(index).toBeGreaterThan(lastIndex);
          lastIndex = index;
        }
        expect(oldNotice.replace(/\s+/g, "")).toBe(expectedNotice?.replace(/\s+/g, ""));
        expect(oldNotice).not.toContain("Commands 1");
        expect(oldNotice).not.toContain("run /login ·");
        expect(session.isAlive()).toBe(true);
        await session.sendText("/allowlist");
        await session.waitForPane((pane) => pane.includes("» allowlist: effective persistent allow rules") && hasEmptyComposer(pane), 5_000);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        const replay = JSON.parse(execFxSync(["replay", tapePath, "--json"], { encoding: "utf8" }));
        expect(replay.frame_count).toBeGreaterThan(0);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/quit exits after a fresh-session handoff times out at an invalid terminal size",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-new-invalid-size-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: { HOME: home, FX_AUTO_UPGRADE: "0", FX_TRACE_LOG: tracePath },
          stderrPath,
          width: 80,
          height: 18,
        });
        await session.waitForComposer(10_000);
        await session.sendText("/allowlist");
        await session.waitForText("» allowlist: effective persistent allow rules", 5_000);
        session.sendLiteralImmediate("/new");
        await session.resizeWindow(78, 3, 0);
        session.sendKeysImmediate(["Enter"]);

        let trace = "";
        for (let attempt = 0; attempt < 100; attempt++) {
          trace = readFileSync(tracePath, "utf8");
          if (trace.includes("live_session_transition_deferred")) break;
          await Bun.sleep(25);
        }
        expect(trace).toContain("live_session_transition_deferred");
        session.sendLiteralImmediate("/quit");
        session.sendKeysImmediate(["Enter"]);
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
        expect(readFileSync(tracePath, "utf8")).toContain("live_session_transition_cancelled reason=resize_timeout");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: MCP startup", () => {
  test(
    "a launch starts no MCP server, and an unresponsive one blocks neither /mcp nor quitting",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-startup-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });

      let requests = 0;
      // The server never answers; its stop below also ends the replies it holds.
      const pending = new Set<() => void>();
      const server = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch: (request) => untilStopped(pending, (async () => {
          await request.text();
          requests += 1;
          return await new Promise<Response>(() => {});
        })(), "test ended"),
      });
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            pending: {
              type: "http",
              url: `http://127.0.0.1:${server.port}`,
              enabled: true,
            },
          },
        }),
      );

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
          },
        });
        const pane = await session.waitForComposer(5_000);
        expect(hasEmptyComposer(pane)).toBe(true);
        // A launch starts no server: nothing reached this one by the time the composer is up. The first `/mcp`
        // command starts it in the background; it never answers, and quitting waits for no server.
        expect(requests).toBe(0);
        await session.sendText("/mcp list");
        const connectDeadline = Date.now() + 5_000;
        while (requests < 1 && Date.now() < connectDeadline) {
          await Bun.sleep(25);
        }
        expect(requests).toBeGreaterThanOrEqual(1);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        server.stop(true);
        endPending(pending);
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "after the first frame the status line names a stdio MCP server whose command is missing, and starts no server",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-missing-")));
      const home = join(root, "home");
      const pidPath = join(root, "works-mcp.pid");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            works: {
              type: "local",
              command: [process.execPath, MODERN_FIXTURE],
              enabled: true,
              environment: { FX_MCP_PID_PATH: pidPath, FX_MCP_MODE: "normal" },
            },
            broken: { type: "local", command: ["fx-e2e-no-such-mcp-program"], enabled: true },
          },
        }),
      );
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: { HOME: home, FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1" },
          stderrPath,
          width: 100,
          height: 30,
        });
        await session.waitForComposer(5_000);
        await session.waitForText("broken command not found · /mcp", 5_000);
        const pane = (await session.capturePaneGrid()).join("\n");
        expect(pane).not.toContain("works command not found");
        // The check reads only the file system: neither server started.
        expect(existsSync(pidPath)).toBe(false);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(5_000)).toBe(true);
        expect(existsSync(pidPath)).toBe(false);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a busy MCP sign-in store doesn't hold up the first frame",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-store-busy-")));
      const home = join(root, "home");
      const store = join(home, ".fx", "mcp-credentials");
      mkdirSync(store, { recursive: true, mode: 0o700 });
      const lock = join(store, "credentials-v3.lock");
      writeFileSync(lock, "", { mode: 0o600 });
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({ mcp: { remote: { type: "http", url: "http://127.0.0.1:9/mcp", enabled: true } } }),
      );
      const tracePath = join(root, "trace.log");
      // Another fx holds the store's lock, so reading the saved logins waits
      // for it, then gives up after 2 s.
      const holder = Bun.spawn(
        ["perl", "-e", 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; $| = 1; print "held\n"; sleep $ARGV[1];', lock, "20"],
        { stdout: "pipe" },
      );
      try {
        const { value } = await holder.stdout.getReader().read();
        expect(new TextDecoder().decode(value)).toBe("held\n");
        session = await TmuxSession.create({
          cwd: root,
          env: { HOME: home, FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1", FX_TRACE_LOG: tracePath },
        });
        await session.waitForComposer(10_000);
        let trace = "";
        const deadline = Date.now() + 10_000;
        while (Date.now() < deadline) {
          trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
          if (trace.includes("MCP credentials not loaded")) break;
          await Bun.sleep(50);
        }
        const gaveUp = trace.indexOf("MCP credentials not loaded err=LockBusy");
        const firstFrame = trace.indexOf("attempt_end outcome=committed");
        expect(gaveUp).toBeGreaterThan(-1);
        expect(firstFrame).toBeGreaterThan(-1);
        // The first frame is drawn while the saved logins are still being read.
        expect(firstFrame).toBeLessThan(gaveUp);
      } finally {
        holder.kill();
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // Before, the menu waited for the saved logins on the UI thread, so /mcp
  // right after launch froze the shell until they were read.
  test(
    "with the MCP sign-in store busy, /mcp opens before the saved logins are read",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-mcp-menu-busy-")));
      const home = join(root, "home");
      const store = join(home, ".fx", "mcp-credentials");
      mkdirSync(store, { recursive: true, mode: 0o700 });
      const lock = join(store, "credentials-v3.lock");
      writeFileSync(lock, "", { mode: 0o600 });
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        JSON.stringify({ mcp: { remote: { type: "http", url: "http://127.0.0.1:9/mcp", enabled: true } } }),
      );
      const tracePath = join(root, "trace.log");
      const loaded = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "").includes("MCP credentials not loaded");
      // Another fx holds the store's lock: reading the saved logins waits 2 s for it.
      const holder = Bun.spawn(
        ["perl", "-e", 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; $| = 1; print "held\n"; sleep $ARGV[1];', lock, "20"],
        { stdout: "pipe" },
      );
      try {
        const { value } = await holder.stdout.getReader().read();
        expect(new TextDecoder().decode(value)).toBe("held\n");
        session = await TmuxSession.create({
          cwd: root,
          env: { HOME: home, FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1", FX_TRACE_LOG: tracePath },
        });
        await session.waitForComposer(10_000);
        expect(loaded()).toBe(false);
        await session.sendText("/mcp");
        await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
        // Still being read when the menu shows.
        expect(loaded()).toBe(false);
        // Once they're read, the menu goes on working.
        const deadline = Date.now() + 10_000;
        while (!loaded() && Date.now() < deadline) await Bun.sleep(50);
        expect(loaded()).toBe(true);
        await session.sendKeys("Enter");
        await session.waitForText("  Remove        /mcp remove --global remote", 5_000);
      } finally {
        holder.kill();
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: standard terminal variables", () => {
  const colorSgr = /\x1b\[(?:[0-9;]*;)?(?:3[0-9]|4[0-9]|9[0-7]|10[0-7])(?:;[0-9;]*)?m/;

  test(
    "NO_COLOR keeps the session and removes its colors",
    async () => {
      // The same screen with and without NO_COLOR, so the check can't pass vacuously.
      const screens: string[] = [];
      for (const noColor of [undefined, "1"]) {
        const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-no-color-")));
        session = await TmuxSession.create({
          env: {
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            NO_COLOR: noColor,
          },
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("/help");
        // A row on the menu's first page, which the visible rows always show.
        await session.waitForPane((pane) => pane.includes("/status"), TIMEOUT);
        screens.push(await session.captureFullScrollbackEscapes());
        await session.kill();
        session = null;
      }
      expect(screens[0]).toMatch(colorSgr);
      expect(screens[1]).not.toMatch(colorSgr);
      expect(screens[1]).toContain("/status");
    },
    TIMEOUT * 2,
  );

  test(
    "TERM=dumb refuses the interactive session and points to fx ask",
    async () => {
      // The session needs cursor movement, which a dumb terminal lacks.
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-dumb-term-")));
      session = await TmuxSession.create({
        env: { HOME: home, FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", TERM: "dumb" },
        remainOnExit: true,
      });
      // The pane's wrapper records fx's exit status as fx exits; tmux can mark
      // the pane dead many seconds later.
      await session.waitForPane(() => session!.recordedExitStatus() !== null, TIMEOUT);
      expect(session.recordedExitStatus()).toBe(1);
      expect(await session.captureFullScrollback()).toContain(
        "fx: TERM=dumb can't show the interactive session; use fx ask, or run fx in a terminal that supports cursor movement",
      );
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: startup errors", () => {
  test(
    "an error that stops startup is shown in plain words, with its name only in the trace",
    async () => {
      // A file where the session store's folder belongs stops the resume with
      // an error fx has no message of its own for.
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-startup-error-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx", "sessions"), { recursive: true });
      writeFileSync(join(home, ".fx", "sessions", "v2"), "not a folder\n");
      writeFileSync(stderrPath, "");
      const quotedFx = shellQuote(FX_BIN);

      try {
        session = await TmuxSession.create({
          cmd: `${quotedFx} --resume 0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b`,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "core",
          },
          stderrPath,
          remainOnExit: true,
        });
        // The pane's wrapper records fx's exit status as fx exits; tmux can
        // mark the pane dead many seconds later.
        await session.waitForPane(() => session!.recordedExitStatus() !== null, TIMEOUT);
        expect(session.recordedExitStatus()).toBe(1);
        expect(readFileSync(stderrPath, "utf8")).toBe("fx: session path unsafe\n");
        expect(readFileSync(tracePath, "utf8")).toContain("interactive error err=SessionPathUnsafe");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a debug recording that cannot start says why",
    async () => {
      // A file-size limit of zero fails the tape's first write as a full disk
      // does. The limit also covers a stderr file, so the message is read from
      // the pane. It also stops an instrumented build's profile writer, so the
      // script points LLVM_PROFILE_FILE into this test's folder: the empty
      // profile then stays out of the PGSO training profiles. Unsetting it is
      // not enough, because the Linux instrumented build falls back to a
      // profile path inside the training folder.
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-recording-fault-")));
      const home = join(root, "home");
      const limited = join(root, "limited.sh");
      mkdirSync(home, { recursive: true });
      writeFileSync(
        limited,
        `#!/bin/sh\ntrap '' XFSZ\nLLVM_PROFILE_FILE=${shellQuote(join(root, "limited-%p.profraw"))}\nexport LLVM_PROFILE_FILE\nulimit -f 0\nexec ${shellQuote(FX_BIN)}\n`,
        { mode: 0o700 },
      );

      try {
        session = await TmuxSession.create({
          cmd: limited,
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_DEBUG_RECORD: "1",
          },
          remainOnExit: true,
        });
        // The pane's wrapper records fx's exit status as fx exits; tmux can
        // mark the pane dead many seconds later.
        await session.waitForPane(() => session!.recordedExitStatus() !== null, TIMEOUT);
        expect(session.recordedExitStatus()).toBe(1);
        const shown = await session.captureFullScrollback();
        expect(shown).toContain("fx: unable to start terminal recording: a file-size limit was reached.");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(ignoresFileModes())(
    "a debug recording in a folder fx cannot write says permission denied",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-recording-denied-")));
      const home = join(root, "home");
      const locked = join(root, "locked");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      mkdirSync(locked);
      chmodSync(locked, 0o500);
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_DEBUG_RECORD: "1",
            FX_RECORD: join(locked, "tape.fxtape"),
          },
          stderrPath,
          remainOnExit: true,
        });
        // The pane's wrapper records fx's exit status as fx exits; tmux can
        // mark the pane dead many seconds later.
        await session.waitForPane(() => session!.recordedExitStatus() !== null, TIMEOUT);
        expect(session.recordedExitStatus()).toBe(1);
        expect(readFileSync(stderrPath, "utf8")).toBe("fx: unable to start terminal recording: permission denied.\n");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        chmodSync(locked, 0o700);
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!canMakeImmutable())(
    "a debug recording into an immutable file says permission denied",
    async () => {
      // An immutable file fails the open with EPERM, which Zig reports apart
      // from the EACCES a read-only folder gives.
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-recording-immutable-")));
      const home = join(root, "home");
      const tape = join(root, "tape.fxtape");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(home, { recursive: true });
      writeFileSync(tape, "");
      writeFileSync(stderrPath, "");
      execFileSync("chflags", ["uchg", tape]);

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_DEBUG_RECORD: "1",
            FX_RECORD: tape,
          },
          stderrPath,
          remainOnExit: true,
        });
        // The pane's wrapper records fx's exit status as fx exits; tmux can
        // mark the pane dead many seconds later.
        await session.waitForPane(() => session!.recordedExitStatus() !== null, TIMEOUT);
        expect(session.recordedExitStatus()).toBe(1);
        expect(readFileSync(stderrPath, "utf8")).toBe("fx: unable to start terminal recording: permission denied.\n");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        spawnSync("chflags", ["-R", "nouchg", root]);
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: credential onboarding", () => {
  test(
    "/provider opens the inline provider picker columns",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-direct-setup-")));
      session = await TmuxSession.create({
        env: {
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          HOME: home,
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "0",
        },
      });

      await session.waitForComposer(TIMEOUT);
      await session.sendText("/provider");
      const picker = await session.waitForPane(
        (pane) =>
          pane.includes("/provider") &&
          pane.includes("vercel") &&
          pane.includes("codex") &&
          pane.includes("grok"),
        TIMEOUT,
      );
      expect(picker).not.toContain("Connections");
      expect(picker).not.toContain("Credential source");
      const providerRows = [...picker.matchAll(/^\s*[›>]?\s*(vercel|google|codex|grok)\b/gm)].map((match) => match[1]);
      expect(providerRows).toEqual(["vercel", "google", "codex", "grok"]);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => pane.includes("oauth") && pane.includes("api-key"),
        TIMEOUT,
      );

      // No key exists anywhere in this environment, so the api-key leaf skips
      // the which-key column and opens the paste field directly.
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Paste or type a key", TIMEOUT);

      await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);
    },
    TIMEOUT,
  );

  test(
    "startup shows credential onboarding on the first frame and Escape remains session-only",
    async () => {
      const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-login-onboarding-")));
      const env = {
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        HOME: home,
        USER: "fx-e2e-login-onboarding",
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_NO_OPEN_BROWSER: "1",
        FX_TEST_SKIP_ONBOARDING: "0",
      };

      session = await TmuxSession.create({ env });

      const initial = await session.waitForText("Welcome to fx", TIMEOUT);
      expect(initial).toContain("Sign in with Vercel");
      expect(initial).toContain("Add an API key");
      expect(initial).toContain("esc to set up later");
      const choiceRows = initial
        .split("\n")
        .map((line) => line.replace(/^\s*›?\s*/, "").trimEnd())
        .filter((line) => /^(Sign in with|Gemini API key|Add an API key)/.test(line))
        .map((line) => line.replace(/\s{2,}.*$/, ""));
      expect(choiceRows).toEqual([
        "Sign in with Vercel",
        "Sign in with Google (AI Ultra)",
        "Gemini API key",
        "Sign in with Codex",
        "Sign in with Grok",
        "Add an API key",
      ]);
      expect(initial).not.toContain("Change team");
      expect(initial).not.toContain("Switch credential");
      expect(initial).not.toContain("Skip for now");

      await session.sendKeys("Escape");
      const skipped = await session.waitForPane(
        (pane) => !pane.includes("Welcome to fx") && !pane.includes("Sign in with Vercel"),
        TIMEOUT,
      );
      expect(skipped).not.toContain("Add an API key");

      await session.kill();
      session = await TmuxSession.create({ env });
      const restarted = await session.waitForText("Welcome to fx", TIMEOUT);
      expect(restarted).toContain("Sign in with Vercel");
      expect(restarted).toContain("Add an API key");
    },
    60_000,
  );
});

describe.skipIf(SKIP_TMUX)("tui: custom themes", () => {
  async function startThemedSession(
    root: string,
    themeFiles: Record<string, unknown>,
    options: {
      fxTheme?: string;
      settingsTheme?: string;
      /** Unset leaves the terminal's mode to its replies. */
      colorFgBg?: string;
      /** The pane's background, which tmux answers OSC 11 with. */
      paneBackground?: string;
      tape?: string;
      gateway?: { baseUrl: string; chatUrl: string };
      /** fx outside tmux in Terminal.app, which redraws its history with RIS. */
      ris?: boolean;
    },
  ): Promise<{ pane: string; escapes: string; stderrPath: string }> {
    const home = join(root, "home");
    const stderrPath = join(root, "stderr.log");
    mkdirSync(join(home, ".fx", "themes"), { recursive: true });
    for (const [file, contents] of Object.entries(themeFiles)) {
      writeFileSync(join(home, ".fx", "themes", file), JSON.stringify(contents));
    }
    if (options.settingsTheme) {
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ theme: options.settingsTheme }),
      );
    }
    writeFileSync(stderrPath, "");

    session = await TmuxSession.create({
      cwd: root,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: options.gateway ? "theme-fixture-key" : undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: options.gateway?.baseUrl,
        FX_GATEWAY_CHAT_URL: options.gateway?.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: options.gateway?.chatUrl,
        FX_MODEL: options.gateway ? FAKE_GATEWAY_MODEL : undefined,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_THEME: options.fxTheme,
        COLORFGBG: options.colorFgBg,
        COLORTERM: undefined,
        TERM_PROGRAM: "Apple_Terminal",
        FX_RECORD: options.tape,
        ...(options.ris ? { TMUX: undefined, TMUX_PANE: undefined } : {}),
      },
      stderrPath,
      width: 100,
      height: 30,
      paneBackground: options.paneBackground,
    });
    const pane = await session.waitForComposer(10_000);
    const escapes = await session.capturePaneEscapes();
    return { pane, escapes, stderrPath };
  }

  test(
    "FX_THEME loads a VS Code theme file from ~/.fx/themes",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx", "themes"), { recursive: true });
      writeFileSync(
        join(home, ".fx", "themes", "e2e-accent.json"),
        JSON.stringify({
          name: "E2E Accent",
          colors: { "editor.foreground": "#FF0000" },
        }),
      );
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: root,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_THEME: "e2e-accent",
            COLORFGBG: "15;0",
            COLORTERM: undefined,
            TERM_PROGRAM: "Apple_Terminal",
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        const pane = await session.waitForComposer(10_000);
        expect(pane).toContain("Run /help for commands");
        const escapes = await session.capturePaneEscapes();
        // editor.foreground #FF0000 quantizes to xterm-256 color 196 without
        // truecolor (Apple_Terminal), and themes the hint text at startup.
        expect(escapes).toContain("38;5;196");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "pinned theme swaps to its sibling variant on a mismatched terminal",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-swap-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {
            "e2e-pair-dark.json": { name: "Pair Dark", type: "dark", colors: { hint: "#0000FF" } },
            "e2e-pair-light.json": { name: "Pair Light", type: "light", colors: { hint: "#00FF00" } },
          },
          { fxTheme: "e2e-pair-dark", colorFgBg: "0;15" }, // light terminal
        );
        expect(pane).toContain("Run /help for commands");
        // The light sibling's hint (#00FF00 -> xterm-256 46) applies, not the
        // pinned dark theme's (#0000FF -> 21).
        expect(escapes).toContain("38;5;46");
        expect(escapes).not.toContain("38;5;21");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a /theme switch out of a pinned theme draws the variant for the terminal's mode, as a start in that theme does",
    async () => {
      // A launch with the theme pinned never learns the terminal's mode, so
      // in a light terminal `/theme geist` could draw geist's dark
      // variant. tmux answers OSC 11 only with a pane background, and
      // then it sends its color-scheme report too, which fx followed before.
      let reply = "";
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(reply));
      const roots: string[] = [];
      // A turn's time and the recording notice's tape path differ by run.
      const normal = (escapes: string) =>
        escapes.replace(/\d+(?:\.\d+)?s(?= \()/g, "Ns").replace(/fx-e2e-theme-unpin-\w+/g, "fx-e2e-theme-unpin-X");
      type Terminal = { colorFgBg?: string; paneBackground?: string };
      // The pane after a styled reply and `/theme geist`, in an fx that
      // started in `theme`: once two reads 300 ms apart agree, or, given
      // `want`, once it matches or 5 s passed, since the terminal's replies
      // may redraw it.
      const afterSwitch = async (theme: string, terminal: Terminal, heading: boolean, task: boolean, want?: string) => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-unpin-")));
        roots.push(root);
        const tape = join(root, "unpin.fxtape");
        reply = `${heading ? "## Head one two\n\n" : ""}text \`code a b\` and [link c d](https://example.com/x) words\n\n${task ? "- [x] done item\n\n" : ""}UNPIN_REPLY_DONE\n`;
        const { stderrPath } = await startThemedSession(root, {}, { settingsTheme: theme, ...terminal, gateway, tape });
        await session!.sendText("Show the styled reply.");
        await session!.waitForReplyAndTurnEnd("UNPIN_REPLY_DONE", TIMEOUT);
        const startup = Buffer.concat((await readWholeStdoutFrames(tape, TIMEOUT)).map((frame) => frame.payload)).toString();
        await session!.sendText("/theme geist");
        await session!.waitForText("theme: geist", TIMEOUT);
        const capture = () => normal(session!.run(["capture-pane", "-t", session!.name, "-e", "-p", "-J"], { stdio: "pipe", encoding: "utf-8" }));
        let escapes = capture();
        if (want === undefined) {
          let previous = "";
          await waitForCondition(() => {
            previous = escapes;
            escapes = capture();
            return escapes === previous;
          }, 5_000, 300);
        } else {
          await waitForCondition(() => (escapes = capture()) === want, 5_000);
        }
        const all = Buffer.concat((await readWholeStdoutFrames(tape, TIMEOUT)).map((frame) => frame.payload)).toString();
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await session!.kill();
        session = null;
        return { escapes, startup, switched: all.slice(startup.length) };
      };
      const backgroundQuery = "\x1b]11;?";
      const expectSameCells = (got: string, want: string, label: string) => {
        const gotRows = got.split("\n");
        const wantRows = want.split("\n");
        const diff = wantRows.flatMap((row, index) =>
          row === gotRows[index] ? [] : [`row ${index}\n  got  ${JSON.stringify(gotRows[index])}\n  want ${JSON.stringify(row)}`],
        );
        if (diff.length > 0) throw new Error(`${label}: the switch draws other cells than a start in geist\n${diff.join("\n")}`);
        expect(gotRows.length).toBe(wantRows.length);
      };
      try {
        const references = new Map<string, string>();
        for (const scenario of [
          // The terminal's mode comes from COLORFGBG.
          { name: "off, light terminal", start: "off", terminal: { colorFgBg: "0;15" }, heading: true },
          // fx's own dark theme leaves its headings without a slot of their
          // own, which no switch can map, so this reply has none.
          { name: "dark, light terminal", start: "dark", terminal: { colorFgBg: "0;15" }, heading: false },
          // Unchanged: a dark terminal, and a terminal whose color-scheme
          // report says light before any OSC 11 reply.
          { name: "off, dark terminal", start: "off", terminal: { colorFgBg: "15;0" }, heading: true },
          { name: "off, light pane", start: "off", terminal: { paneBackground: "#ffffff" }, heading: true },
          // A dark terminal whose COLORFGBG still says
          // light, as a tmux or ssh session started from a light terminal
          // keeps it. The terminal's own reply wins.
          { name: "off, dark pane, light COLORFGBG", start: "off", terminal: { colorFgBg: "0;15", paneBackground: "#000000" }, heading: true },
          // On a dark 256-color terminal, a switch out of fx's own dark theme
          // must not draw inline code in the hint color (38;5;254) or the
          // check mark in the warning color (38;5;214), as it would if those
          // builtin slots shared one escape.
          { name: "dark, dark terminal", start: "dark", terminal: { colorFgBg: "15;0" }, heading: false, task: true },
        ]) {
          const task = "task" in scenario && scenario.task === true;
          const key = JSON.stringify([scenario.terminal, scenario.heading, task]);
          if (!references.has(key)) references.set(key, (await afterSwitch("geist", scenario.terminal, scenario.heading, task)).escapes);
          const want = references.get(key)!;
          const got = await afterSwitch(scenario.start, scenario.terminal, scenario.heading, task, want);
          expectSameCells(got.escapes, want, scenario.name);
          // A pinned start asks the terminal nothing; the switch reads its
          // background.
          expect(got.startup).not.toContain(backgroundQuery);
          expect(got.switched).toContain(backgroundQuery);
        }
      } finally {
        gateway.stop();
        if (session) {
          await session.kill();
          session = null;
        }
        for (const root of roots) rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  test(
    "pinned theme falls back to the builtin variant when no sibling exists",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-fallback-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {
            "e2e-pair-dark.json": { name: "Pair Dark", type: "dark", colors: { hint: "#0000FF" } },
          },
          { fxTheme: "e2e-pair-dark", colorFgBg: "0;15" }, // light terminal, no e2e-pair-light.json on disk
        );
        expect(pane).toContain("Run /help for commands");
        // Builtin fx-light hint, not the mismatched dark theme's blue.
        expect(escapes).toContain("38;5;235");
        expect(escapes).not.toContain("38;5;21");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a sibling whose declared variant also mismatches falls back to builtin",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-misdeclared-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {
            "e2e-pair-dark.json": { name: "Pair Dark", type: "dark", colors: { hint: "#0000FF" } },
            // Misdeclared: named -light but says dark, with a green marker.
            "e2e-pair-light.json": { name: "Pair Light", type: "dark", colors: { hint: "#00FF00" } },
          },
          { fxTheme: "e2e-pair-dark", colorFgBg: "0;15" }, // light terminal
        );
        expect(pane).toContain("Run /help for commands");
        expect(escapes).toContain("38;5;235");
        expect(escapes).not.toContain("38;5;46");
        expect(escapes).not.toContain("38;5;21");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a theme's background is set while fx runs and given back when it quits, in a terminal of the other mode too",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-background-")));
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("HOLLY_REPLY_OK"));
      try {
        const tape = join(root, "background.fxtape");
        const { pane, stderrPath } = await startThemedSession(
          root,
          { "xmas.json": { type: "dark", background: "#0b3d0b", colors: { hint: "#FF0000" } } },
          { settingsTheme: "xmas", colorFgBg: "0;15", tape, gateway }, // a light terminal
        );
        expect(pane).toContain("Run /help for commands");
        await session!.sendText("deck the halls");
        await session!.waitForReplyAndTurnEnd("HOLLY_REPLY_OK", 10_000);
        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(10_000)).toBe(true);
        const written = Buffer.concat(stdoutFrames(tape).map((frame) => frame.payload)).toString("latin1");
        const set = written.indexOf("\x1b]11;#0b3d0b\x1b\\");
        const reply = written.lastIndexOf("HOLLY_REPLY_OK");
        const reset = written.indexOf("\x1b]111\x1b\\");
        // Set once before the reply, kept through the turn, given back at the end.
        expect(set).toBeGreaterThanOrEqual(0);
        expect(reply).toBeGreaterThan(set);
        expect(reset).toBeGreaterThan(reply);
        expect(written.indexOf("\x1b]11;", set + 1)).toBe(-1);
        expect(gateway.requests).toHaveLength(1);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a switch to a theme without colors on a terminal fx resets with RIS gives the terminal its own colors back",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-ris-switch-")));
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("HOLLY_REPLY_OK"));
      try {
        const tape = join(root, "ris-switch.fxtape");
        const { stderrPath } = await startThemedSession(
          root,
          { "xmas.json": { type: "dark", background: "#0b3d0b", colors: { foreground: "#f4f0e0" } } },
          { settingsTheme: "xmas", colorFgBg: "15;0", tape, gateway, ris: true },
        );
        // tmux keeps OSC 10 and 11 colors over RIS, as xterm, VTE, and kitty do.
        const paneColors = () =>
          session!.run(["display-message", "-t", session!.name, "-p", "#{pane_bg}|#{pane_fg}"], { encoding: "utf8" }).trim();
        // The request proves the profile's gateway reached fx itself.
        await session!.sendText("deck the halls");
        await session!.waitForReplyAndTurnEnd("HOLLY_REPLY_OK", 10_000);
        expect(gateway.requests).toHaveLength(1);
        expect(paneColors()).toBe("#0b3d0b|#f4f0e0");

        await session!.sendText("/theme fx");
        await session!.waitForText("theme: fx", 5_000);
        expect(await waitForCondition(() => paneColors() === "default|default", 5_000)).toBe(true);
        await session!.sendText("/quit");
        expect(await session!.waitForSessionEnd(10_000)).toBe(true);
        // The switch reset the terminal with RIS, so fx ran outside tmux.
        const written = Buffer.concat(stdoutFrames(tape).map((frame) => frame.payload)).toString("latin1");
        expect(written.indexOf("\x1bc", written.indexOf("\x1b]11;#0b3d0b\x1b\\"))).toBeGreaterThan(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        gateway.stop();
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "settings.json theme applies without FX_THEME",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-settings-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {
            "e2e-accent.json": { name: "E2E Accent", type: "dark", colors: { hint: "#FF0000" } },
          },
          { settingsTheme: "e2e-accent", colorFgBg: "15;0" }, // dark terminal, no FX_THEME
        );
        expect(pane).toContain("Run /help for commands");
        // The configured theme's hint (#FF0000 -> xterm-256 196) applies.
        expect(escapes).toContain("38;5;196");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "FX_THEME wins over the settings.json theme",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-precedence-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {
            "e2e-accent.json": { name: "E2E Accent", type: "dark", colors: { hint: "#FF0000" } },
          },
          { settingsTheme: "e2e-accent", fxTheme: "dark", colorFgBg: "15;0" },
        );
        expect(pane).toContain("Run /help for commands");
        // Builtin fx-dark hint (255), not the configured theme's red.
        expect(escapes).toContain("38;5;255");
        expect(escapes).not.toContain("38;5;196");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // A theme name this fx cannot show, from a newer build, a removed file, or
  // a typo, says so once with the name and the fix, and fx keeps its own
  // colors.
  async function expectThemeFallbackNotice(
    root: string,
    options: { fxTheme?: string; settingsTheme?: string },
    expected: string,
  ) {
    const { escapes, stderrPath } = await startThemedSession(root, {}, { ...options, colorFgBg: "15;0" });
    const pane = (
      await session!.waitForPane((current) => current.replace(/\s+/g, " ").includes(expected), 8_000)
    ).replace(/\s+/g, " ");
    expect(pane).toContain(expected);
    expect(pane.split("so fx uses its own colors").length - 1).toBe(1);
    // fx's own dark hint color, not the terminal's plain text.
    expect(escapes).toContain("38;5;255");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }

  for (const scenario of [
    {
      name: "a settings.json theme this fx does not have says so once and keeps fx's own colors",
      options: { settingsTheme: "geist-from-a-newer-build" },
      expected:
        "theme: settings.json names geist-from-a-newer-build, which this fx doesn't have, so fx uses its own colors · pick one with /theme, or run fx config set theme fx",
    },
    {
      name: "an FX_THEME this fx does not have says so once and keeps fx's own colors",
      options: { fxTheme: "typo-theme", settingsTheme: "fx" },
      expected:
        "theme: FX_THEME names typo-theme, which this fx doesn't have, so fx uses its own colors · unset FX_THEME, or set it to a theme /theme lists",
    },
    {
      name: "a settings.json theme whose file is broken names the file and why, and keeps fx's own colors",
      options: { settingsTheme: "mine" },
      brokenFile: "mine.json",
      expected:
        "theme: settings.json names mine, but ~/.fx/themes/mine.json is not valid JSON, so fx uses its own colors · fix the file, or pick another with /theme",
    },
  ]) {
    test(
      scenario.name,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-fallback-")));
        try {
          if (scenario.brokenFile) {
            mkdirSync(join(root, "home", ".fx", "themes"), { recursive: true });
            writeFileSync(join(root, "home", ".fx", "themes", scenario.brokenFile), '{ "type": "dark", "colors": ');
          }
          await expectThemeFallbackNotice(root, scenario.options, scenario.expected);
        } finally {
          if (session) {
            await session.kill();
            session = null;
          }
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "after a settings.json theme this fx does not have, /theme says fx shows its own colors",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-shown-")));
      const flat = (text: string) => text.replace(/\s+/g, "");
      try {
        mkdirSync(join(root, "home", ".fx", "themes"), { recursive: true });
        writeFileSync(join(root, "home", ".fx", "themes", "half.json"), '{ "type": "dark", "colors": ');
        const { stderrPath } = await startThemedSession(root, {}, { settingsTheme: "nope", colorFgBg: "15;0" });
        await session!.waitForPane((pane) => flat(pane).includes(flat("settings.json names nope, which this fx doesn't have")), 8_000);
        await session!.sendText("/theme half");
        const refused = "~/.fx/themes/half.json is not valid JSON, so fx uses its own colors · fix the file, or pick another with /theme";
        const pane = await session!.waitForPane((current) => flat(current).includes(flat(refused)), 8_000);
        expect(flat(pane)).not.toContain(flat("fx keeps nope"));
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const scenario of [
    { name: "theme off in settings.json starts in the terminal's own colors", options: { settingsTheme: "off" } },
    { name: "FX_THEME=off wins over a settings.json theme", options: { fxTheme: "off", settingsTheme: "geist" } },
  ]) {
    test(
      scenario.name,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-off-")));
        try {
          const { pane, escapes, stderrPath } = await startThemedSession(root, {}, { ...scenario.options, colorFgBg: "15;0" });
          expect(pane).toContain("Run /help for commands");
          expect(escapes).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);
          expect(escapes).toContain("\x1b[90m");
          expect(pane).not.toContain("theme:");
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) {
            await session.kill();
            session = null;
          }
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "a running fx follows the theme another surface chooses, and edits to the active theme's file",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-live-")));
      const home = join(root, "home");
      const settingsPath = join(home, ".fx", "settings.json");
      const minePath = join(home, ".fx", "themes", "mine.json");
      // Wrapping can break a line after a slash, with no space to keep.
      const flat = (text: string) => text.replace(/\s+/g, "");
      const env = {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_THEME: undefined,
      };
      const waitForEscapes = async (check: (escapes: string) => boolean) => {
        const deadline = Date.now() + 8_000;
        let escapes = await session!.capturePaneEscapes();
        while (!check(escapes) && Date.now() < deadline) {
          await Bun.sleep(100);
          escapes = await session!.capturePaneEscapes();
        }
        return escapes;
      };
      try {
        // Exact 256-color cube colors: #D7AF5F is 179 and #5FAFD7 is 74.
        const { escapes } = await startThemedSession(
          root,
          { "mine.json": { type: "dark", colors: { hint: "#D7AF5F" } } },
          { settingsTheme: "mine", colorFgBg: "15;0" },
        );
        expect(escapes).toContain("38;5;179");

        // fx config set in another shell reaches the running fx.
        const set = await runFx(["config", "set", "theme", "dotmatrix"], { cwd: root, env });
        expect(set.code).toBe(0);
        await session!.waitForText("theme: dotmatrix · from settings.json", 8_000);

        // So does a hand edit of settings.json, off included.
        writeFileSync(settingsPath, JSON.stringify({ theme: "off" }));
        await session!.waitForText("theme: off · from settings.json", 8_000);
        expect(await waitForEscapes((current) => !/\x1b\[[0-9;]*[34]8;[25];/.test(current))).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);

        // A name this fx does not have says so once, and the theme stays.
        writeFileSync(settingsPath, JSON.stringify({ theme: "nope" }));
        const kept = "settings.json names nope, which this fx doesn't have, so fx keeps off · pick one with /theme, or run fx config set theme fx";
        // Later checks of the same file stay quiet: `src/core/app/app_theme_runtime.zig`
        // "a settings theme this fx does not have says so once while the file stays the same".
        await session!.waitForPane((pane) => flat(pane).includes(flat(kept)), 8_000);
        expect(flat(await session!.capturePane()).split(flat(kept)).length - 1).toBe(1);
        expect(await session!.capturePaneEscapes()).not.toMatch(/\x1b\[[0-9;]*[34]8;[25];/);

        expect((await runFx(["config", "set", "theme", "mine"], { cwd: root, env })).code).toBe(0);
        await session!.waitForText("theme: mine · from settings.json", 8_000);
        expect(await waitForEscapes((current) => current.includes("38;5;179"))).toContain("38;5;179");

        // An edit to the active theme's file recolors fx.
        writeFileSync(minePath, JSON.stringify({ type: "dark", colors: { hint: "#5FAFD7" } }));
        expect(await waitForEscapes((current) => current.includes("38;5;74"))).toContain("38;5;74");

        // An edit that breaks it keeps its colors and says why.
        writeFileSync(minePath, '{ "type": "dark", "colors": ');
        await session!.waitForPane(
          (pane) => flat(pane).includes(flat("~/.fx/themes/mine.json is not valid JSON, so fx keeps mine's colors · fix the file, or pick another with /theme")),
          8_000,
        );
        expect(await session!.capturePaneEscapes()).toContain("38;5;74");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  test(
    "settings-pinned variant ignores live terminal mode flips",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-pin-")));
      try {
        const { pane, escapes, stderrPath } = await startThemedSession(
          root,
          {},
          { settingsTheme: "dark", colorFgBg: "15;0" }, // dark terminal, pinned dark
        );
        expect(pane).toContain("Run /help for commands");
        expect(escapes).toContain("38;5;255"); // fx-dark hint
        expect(escapes).not.toContain("38;5;235"); // fx-light hint

        // The terminal reports a light-mode change mid-session (DEC 997);
        // a pinned variant must not follow it.
        session!.sendKeysImmediate(["-H", "1b", "5b", "3f", "39", "39", "37", "3b", "32", "6e"]);
        await new Promise((resolve) => setTimeout(resolve, 1500));

        const after = await session!.capturePaneEscapes();
        expect(after).toContain("38;5;255");
        expect(after).not.toContain("38;5;235");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: theme notifications", () => {
  const notificationsOff = "\x1b[?2031l";
  const notificationsOn = "\x1b[?2031h";

  function notificationsOnAfterLastOff(bytes: string): boolean {
    const off = bytes.lastIndexOf(notificationsOff);
    return off >= 0 && bytes.indexOf(notificationsOn, off) > off;
  }

  test(
    "turns theme notifications on again after a job-control resume",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-theme-resume-")));
      const home = join(root, "home");
      const stderrPath = join(root, "stderr.log");
      const capturePath = join(root, "pane-output.bin");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(stderrPath, "");
      writeFileSync(capturePath, "");
      try {
        session = await TmuxSession.create({
          cmd: "/bin/sh -i",
          cwd: root,
          isolated: true,
          remainOnExit: true,
          width: 100,
          height: 30,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_THEME: undefined,
            FX_SOUND: "0",
            PS1: "THEME_SHELL> ",
          },
        });
        await session.waitForText("THEME_SHELL>", TIMEOUT);
        session.startPaneOutputCapture(capturePath);
        await session.sendText(`${shellQuote(FX_BIN)} 2>${shellQuote(stderrPath)}`);
        await session.waitForComposer(10_000);

        // The suspend restore turns theme notifications off, so the terminal
        // stops reporting light and dark switches until fx turns them on again.
        await session.sendKeys("C-z");
        await session.waitForPane((pane) => /stopped|suspended/i.test(pane), TIMEOUT);
        expect(readFileSync(capturePath, "latin1")).toContain(notificationsOff);

        await session.sendText("fg");
        await session.waitForComposer(10_000);
        await session.waitForPane(
          () => notificationsOnAfterLastOff(readFileSync(capturePath, "latin1")),
          10_000,
        );
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(!tmuxAvailable())("tui: a new folder opens straight to the composer", () => {
  let gatewayToStop: { stop: () => void } | null = null;

  afterEach(() => {
    gatewayToStop?.stop();
    gatewayToStop = null;
  });

  test(
    "a new repository sends the launch prompt and starts profile MCP servers at once, and holds an unapproved project server",
    async () => {
      const root = makeSkillFixtureRoot();
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      const profilePidPath = join(repo, "profile-mcp.pid");
      const profileWireLogPath = join(repo, "profile-mcp-wire.jsonl");
      const projectPidPath = join(repo, "project-mcp.pid");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(join(repo, ".fx", "skills", "hello"), { recursive: true });
      execFileSync("git", ["init"], { cwd: repo, stdio: "pipe" });
      writeFileSync(join(repo, "AGENTS.md"), "# Project instructions\n");
      writeFileSync(
        join(repo, ".fx", "skills", "hello", "SKILL.md"),
        "---\nname: hello\ndescription: Says hello\n---\nSay hello.\n",
      );
      writeFileSync(
        join(home, ".fx", "mcp.json"),
        `${JSON.stringify({
          mcp: {
            profile: {
              type: "local",
              command: [process.execPath, MODERN_FIXTURE],
              enabled: true,
              environment: {
                FX_MCP_WIRE_LOG: profileWireLogPath,
                FX_MCP_PID_PATH: profilePidPath,
                FX_MCP_MODE: "normal",
              },
            },
          },
        })}\n`,
      );
      writeFileSync(
        join(repo, ".mcp.json"),
        `${JSON.stringify({
          mcpServers: {
            project: {
              command: process.execPath,
              args: [MODERN_FIXTURE],
              env: { FX_MCP_PID_PATH: projectPidPath, FX_MCP_MODE: "normal" },
            },
          },
        })}\n`,
      );
      writeFileSync(stderrPath, "");
      const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("NEW_FOLDER_OK"));
      gatewayToStop = gateway;
      const quotedFx = shellQuote(FX_BIN);

      try {
        session = await TmuxSession.create({
          cmd: `${quotedFx} "say hi"`,
          cwd: repo,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "new-folder-fixture-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        await session.waitForText("NEW_FOLDER_OK", 15_000);
        expect(gateway.requestCount()).toBe(1);
        expect(gateway.requests[0]!.body).toContain("say hi");
        const grid = await session.capturePaneGrid();
        expect(grid.join("\n")).not.toContain("Folder access");

        await session.waitForPane(
          () =>
            existsSync(profilePidPath) &&
            existsSync(profileWireLogPath) &&
            readFileSync(profileWireLogPath, "utf8").includes("\"tools/list\""),
          10_000,
        );
        expect(existsSync(projectPidPath)).toBe(false);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "the home folder opens straight to the composer",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-new-folder-home-")));
      const home = realpathSync(createIsolatedTestHome());
      const stderrPath = join(root, "stderr.log");
      writeFileSync(stderrPath, "");

      try {
        session = await TmuxSession.create({
          cwd: home,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
          },
          stderrPath,
          width: 100,
          height: 30,
        });

        await session.waitForComposer(15_000);
        const grid = await session.capturePaneGrid();
        expect(grid.join("\n")).not.toContain("Folder access");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  const TRUST_LINE =
    "This repo contains .mcp.json – it's ignored until you trust this folder. Run /trust.";

  function writeTrustRepo(repo: string, pidPath: string, wireLogPath: string): void {
    mkdirSync(repo);
    execFileSync("git", ["init"], { cwd: repo, stdio: "pipe" });
    writeTrustMcpJson(repo, pidPath, wireLogPath);
  }

  function writeTrustMcpJson(repo: string, pidPath: string, wireLogPath: string): void {
    writeFileSync(
      join(repo, ".mcp.json"),
      `${JSON.stringify({
        mcpServers: {
          project: {
            command: process.execPath,
            args: [MODERN_FIXTURE],
            env: {
              FX_MCP_PID_PATH: pidPath,
              FX_MCP_WIRE_LOG: wireLogPath,
              FX_MCP_MODE: "normal",
            },
          },
        },
      })}\n`,
    );
  }

  function startTrustSession(repo: string, home: string, stderrPath: string): Promise<TmuxSession> {
    return TmuxSession.create({
      cwd: repo,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
      },
      stderrPath,
      width: 120,
      height: 30,
    });
  }

  function projectServerStarted(pidPath: string, wireLogPath: string): boolean {
    return existsSync(pidPath) &&
      existsSync(wireLogPath) &&
      readFileSync(wireLogPath, "utf8").includes("\"tools/list\"");
  }

  function trustSaved(settingsPath: string, repoKey: string): boolean {
    if (!existsSync(settingsPath)) return false;
    const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
    const approved = settings.workspaces?.[repoKey]?.enabledMcpjsonServers;
    return Array.isArray(approved) && approved.some((e: string) => /\t[0-9a-f]{16}$/.test(e));
  }

  test(
    "a repo's .mcp.json waits for /trust, which starts it and is remembered",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-remember-")));
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      const restartStderrPath = join(root, "restart-stderr.log");
      const pidPath = join(repo, "project-mcp.pid");
      const wireLogPath = join(repo, "project-mcp-wire.jsonl");
      const settingsPath = join(home, ".fx", "settings.json");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeTrustRepo(repo, pidPath, wireLogPath);
      const repoKey = realpathSync(repo);
      writeFileSync(stderrPath, "");
      writeFileSync(restartStderrPath, "");

      try {
        session = await startTrustSession(repo, home, stderrPath);
        await session.waitForComposer(15_000);
        const pane = await session.waitForText(TRUST_LINE, 15_000);
        expect(hasEmptyComposer(pane)).toBe(true);
        const grid = await session.capturePaneGrid();
        expect(grid.filter((line) => line.includes(TRUST_LINE))).toHaveLength(1);
        expect(existsSync(pidPath)).toBe(false);

        await session.sendText("/trust");
        await session.waitForPane(
          () => trustSaved(settingsPath, repoKey) && projectServerStarted(pidPath, wireLogPath),
          15_000,
        );
        const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(settings.workspaces[repoKey].enableAllProjectMcpServers).toBeUndefined();
        expect(settings.workspaces[repoKey].enabledMcpjsonServers).toEqual([expect.stringMatching(/^project\t[0-9a-f]{16}$/)]);
        await session.kill();
        session = null;
        rmSync(pidPath, { force: true });
        rmSync(wireLogPath, { force: true });

        session = await startTrustSession(repo, home, restartStderrPath);
        await session.waitForComposer(15_000);
        // The trust is remembered: the next launch starts no server, and `/mcp show` needs it, which starts it.
        await session.sendText("/mcp show project");
        await session.waitForPane(() => projectServerStarted(pidPath, wireLogPath), 15_000);
        const restartGrid = await session.capturePaneGrid();
        expect(restartGrid.join("\n")).not.toContain("This repo contains .mcp.json");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(readFileSync(restartStderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/trust in a folder without .mcp.json servers saves nothing",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-no-servers-")));
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      const settingsPath = join(home, ".fx", "settings.json");
      mkdirSync(repo);
      execFileSync("git", ["init"], { cwd: repo, stdio: "pipe" });
      const repoKey = realpathSync(repo);
      writeFileSync(stderrPath, "");

      try {
        session = await startTrustSession(repo, home, stderrPath);
        await session.waitForComposer(15_000);
        const grid = await session.capturePaneGrid();
        expect(grid.join("\n")).not.toContain("This repo contains .mcp.json");

        await session.sendText("/trust");
        await session.waitForText("This folder's .mcp.json has no servers to trust.", 15_000);
        expect(trustSaved(settingsPath, repoKey)).toBe(false);
        if (existsSync(settingsPath)) {
          const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
          expect(settings.workspaces?.[repoKey]?.enableAllProjectMcpServers).toBeUndefined();
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/trust reads a .mcp.json added after fx started",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-added-")));
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      const pidPath = join(repo, "project-mcp.pid");
      const wireLogPath = join(repo, "project-mcp-wire.jsonl");
      const settingsPath = join(home, ".fx", "settings.json");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(repo);
      execFileSync("git", ["init"], { cwd: repo, stdio: "pipe" });
      const repoKey = realpathSync(repo);
      writeFileSync(stderrPath, "");

      try {
        session = await startTrustSession(repo, home, stderrPath);
        await session.waitForComposer(15_000);
        expect((await session.capturePaneGrid()).join("\n")).not.toContain(TRUST_LINE);

        writeTrustMcpJson(repo, pidPath, wireLogPath);
        await session.sendText("/trust");
        await session.waitForPane(
          () => trustSaved(settingsPath, repoKey) && projectServerStarted(pidPath, wireLogPath),
          15_000,
        );
        expect((await session.capturePaneGrid()).join("\n")).not.toContain("has no servers to trust");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/trust refuses when .mcp.json was deleted after fx started",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-deleted-")));
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      const pidPath = join(repo, "project-mcp.pid");
      const wireLogPath = join(repo, "project-mcp-wire.jsonl");
      const settingsPath = join(home, ".fx", "settings.json");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeTrustRepo(repo, pidPath, wireLogPath);
      const repoKey = realpathSync(repo);
      writeFileSync(stderrPath, "");

      try {
        session = await startTrustSession(repo, home, stderrPath);
        await session.waitForComposer(15_000);
        await session.waitForText(TRUST_LINE, 15_000);

        rmSync(join(repo, ".mcp.json"));
        await session.sendText("/trust");
        await session.waitForText("This folder's .mcp.json has no servers to trust.", 15_000);
        expect(trustSaved(settingsPath, repoKey)).toBe(false);
        expect(existsSync(pidPath)).toBe(false);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/mcp reject keeps a server off after /trust",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-reject-")));
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      const keepPidPath = join(repo, "keep-mcp.pid");
      const keepWireLogPath = join(repo, "keep-mcp-wire.jsonl");
      const nopePidPath = join(repo, "nope-mcp.pid");
      const nopeWireLogPath = join(repo, "nope-mcp-wire.jsonl");
      const settingsPath = join(home, ".fx", "settings.json");
      const projectServer = (pidPath: string, wireLogPath: string) => ({
        command: process.execPath,
        args: [MODERN_FIXTURE],
        env: {
          FX_MCP_PID_PATH: pidPath,
          FX_MCP_WIRE_LOG: wireLogPath,
          FX_MCP_MODE: "normal",
        },
      });
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(repo);
      execFileSync("git", ["init"], { cwd: repo, stdio: "pipe" });
      writeFileSync(
        join(repo, ".mcp.json"),
        `${JSON.stringify({
          mcpServers: {
            keep: projectServer(keepPidPath, keepWireLogPath),
            nope: projectServer(nopePidPath, nopeWireLogPath),
          },
        })}\n`,
      );
      const repoKey = realpathSync(repo);
      writeFileSync(stderrPath, "");

      try {
        session = await startTrustSession(repo, home, stderrPath);
        await session.waitForComposer(15_000);
        await session.waitForText(TRUST_LINE, 15_000);

        await session.sendText("/mcp reject nope");
        await session.waitForText("Rejected nope. fx won't start it in this project.", 15_000);

        await session.sendText("/trust");
        await session.waitForPane(
          () => trustSaved(settingsPath, repoKey) && projectServerStarted(keepPidPath, keepWireLogPath),
          15_000,
        );
        expect(existsSync(nopePidPath)).toBe(false);
        const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
        expect(settings.workspaces[repoKey].disabledMcpjsonServers).toContain("nope");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/trust refuses a parent of the home folder and the profile folder",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-special-")));
      const home = realpathSync(createIsolatedTestHome());
      const stderrPath = join(root, "stderr.log");
      const settingsPath = join(home, ".fx", "settings.json");
      const refusal = "fx doesn't trust this folder as a whole. Approve one server with /mcp approve NAME.";
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeFileSync(stderrPath, "");

      try {
        for (const folder of [realpathSync(dirname(home)), realpathSync(join(home, ".fx"))]) {
          session = await startTrustSession(folder, home, stderrPath);
          await session.waitForComposer(15_000);
          await session.sendText("/trust");
          await session.waitForText(refusal, 15_000);
          const workspaces = existsSync(settingsPath)
            ? JSON.parse(readFileSync(settingsPath, "utf8")).workspaces ?? {}
            : {};
          expect(workspaces[folder]).toBeUndefined();
          await session.kill();
          session = null;
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        }
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "/trust prints only server names without commands, args, or URLs",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-names-")));
      try {
        const cases = [
          {
            label: "two",
            config: {
              mcpServers: {
                docs: {
                  command: "/usr/bin/true",
                  args: [
                    "postgres://alice:tok_test_TRUST_PG@db/app",
                    "--token",
                    "tok_test_TRUST_T",
                    "--secret=tok_test_TRUST_S",
                    "-H",
                    "Authorization: Bearer tok_test_TRUST_H",
                  ],
                },
                db: { type: "http", url: "http://127.0.0.1:1/mcp?token=tok_test_TRUST_HTTP" },
              },
            },
            want: "Trusted this folder. Approved its MCP servers: docs, db",
            hidden: ["tok_test_TRUST", "postgres://", "--token", "Authorization", "127.0.0.1", "/usr/bin/true"],
          },
          {
            label: "five",
            config: {
              mcpServers: Object.fromEntries(
                [1, 2, 3, 4, 5].map((i) => [`s${i}`, { command: "/usr/bin/true", args: [`--token=tok_test_TRUST_${i}`] }]),
              ),
            },
            want: "Trusted this folder. Approved its MCP servers: s1, s2, s3 and 2 more",
            hidden: ["tok_test_TRUST", "/usr/bin/true", "s4"],
          },
        ] as const;

        for (const tc of cases) {
          const home = realpathSync(createIsolatedTestHome());
          const repo = join(root, tc.label);
          const stderrPath = join(root, `${tc.label}-stderr.log`);
          const tracePath = join(home, "trust.log");
          const settingsPath = join(home, ".fx", "settings.json");
          mkdirSync(join(home, ".fx"), { recursive: true });
          mkdirSync(repo, { recursive: true });
          execFileSync("git", ["init"], { cwd: repo, stdio: "pipe" });
          writeFileSync(join(repo, ".mcp.json"), `${JSON.stringify(tc.config)}\n`);
          writeFileSync(stderrPath, "");
          const repoKey = realpathSync(repo);
          try {
            session = await TmuxSession.create({
              cwd: repo,
              env: {
                HOME: home,
                AI_GATEWAY_API_KEY: undefined,
                VERCEL_OIDC_TOKEN: undefined,
                FX_AUTO_UPGRADE: "0",
                FX_DISABLE_KEYCHAIN: "1",
                FX_TEST_SKIP_ONBOARDING: "1",
                FX_TRACE_LOG: tracePath,
                FX_TRACE_SCOPES: "mcp",
              },
              stderrPath,
              width: 120,
              height: 30,
            });
            await session.waitForComposer(15_000);
            await session.waitForText(TRUST_LINE, 15_000);
            await session.sendText("/trust");
            const pane = await session.waitForPane(
              (text) => text.includes(tc.want) && trustSaved(settingsPath, repoKey),
              15_000,
            );
            const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
            for (const bad of tc.hidden) {
              expect(pane, `case=${tc.label} trace=${tracePath}`).not.toContain(bad);
            }
            expect(trace, `case=${tc.label} trace=${tracePath}`).not.toContain("tok_test_TRUST");
          } finally {
            if (session) {
              await session.kill();
              session = null;
            }
            cleanupIsolatedTestHome(home);
          }
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "Ctrl+C exits at startup",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-trust-ctrl-c-")));
      const home = realpathSync(createIsolatedTestHome());
      const repo = join(root, "repo");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      writeTrustRepo(repo, join(repo, "project-mcp.pid"), join(repo, "project-mcp-wire.jsonl"));
      writeFileSync(stderrPath, "");

      try {
        session = await startTrustSession(repo, home, stderrPath);
        await session.waitForComposer(15_000);
        await session.sendKeys("C-c");
        await session.waitForText("press ctrl+c again to exit", 5_000);
        await session.sendKeys("C-c");
        expect(await session.waitForSessionEnd(10_000)).toBe(true);
        expect(session.recordedExitStatus()).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        rmSync(root, { recursive: true, force: true });
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );
});

describe.skipIf(SKIP_TMUX)("tui: exit cleanup", () => {
  test(
    "/exit while a reply streams clears the Generating row and matches the resumed conversation text",
    async () => {
      const home = createIsolatedTestHome();
      const encoder = new TextEncoder();
      let closeStream: (() => void) | null = null;
      const gateway = startDynamicFakeGateway(() => {
        const body = new ReadableStream<Uint8Array>({
          start(controller) {
            const sendChunk = (delta: string) => {
              const payload = JSON.stringify({
                type: "text-delta",
                id: "answer_1",
                delta,
              });
              controller.enqueue(encoder.encode(`data: ${payload}\n\n`));
            };
            sendChunk("streamed complete line 01\nstreamed complete line 02\n");
            sendChunk("partial streamed line 99");
            closeStream = () => {
              try { controller.close(); } catch {}
            };
          },
        });
        return new Response(body, {
          status: 200,
          headers: { "content-type": "text/event-stream", "cache-control": "no-cache" },
        });
      });

      const sharedEnv = {
        HOME: home,
        FX_AUTO_UPGRADE: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        AI_GATEWAY_API_KEY: "test-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "ask",
      };

      const extractConversationLines = (pane: string) =>
        pane
          .split("\n")
          .map((line) => line.trim())
          .filter((line) => !line.startsWith("» session resumed:") && (line.includes("streamed") || line.includes("stream please")));

      try {
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)}; printf 'FX_EXITED\\n'; sleep 30`,
          width: 90,
          height: 26,
          env: sharedEnv,
        });
        await session.waitForComposer(15_000);
        await session.sendText("stream please");
        await session.waitForText("partial streamed line 99", 10_000);
        await session.sendText("/exit");
        const finalPane = await session.waitForText("FX_EXITED", 10_000);
        expect(finalPane).not.toContain("Generating");
        expect(finalPane).toContain("Resume this session with:");
        const resumeId = finalPane.match(/Resume this session with:\s*\n\s*fx --resume (\S+)/)?.[1];
        expect(resumeId).toBeTruthy();
        const exitConversation = extractConversationLines(finalPane);
        expect(exitConversation).toEqual([
          "┃ stream please",
          "streamed complete line 01",
          "streamed complete line 02",
          "partial streamed line 99",
        ]);
        await session.kill();
        session = null;

        // Resume the saved session and verify the rendered conversation text matches exactly.
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(resumeId!)}`,
          width: 90,
          height: 26,
          env: sharedEnv,
        });
        await session.waitForComposer(15_000);
        const resumedPane = await session.waitForText("partial streamed line 99", 10_000);
        expect(extractConversationLines(resumedPane)).toEqual(exitConversation);
      } finally {
        closeStream?.();
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "idle SIGTERM preserves conversation and shell lines, clears footer, and prints resume hint",
    async () => {
      const home = createIsolatedTestHome();
      const gateway = startDynamicFakeGateway(() =>
        fakeGatewayFinalText("completed reply stays on screen"),
      );
      try {
        session = await TmuxSession.create({
          cmd: `/bin/sh -c 'printf "SHELL-ABOVE-SIGNAL\\n"; exec "$1"' _ ${shellQuote(FX_BIN)}`,
          width: 90,
          height: 26,
          remainOnExit: true,
          stderrPath: join(home, "sigterm-stderr.log"),
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            AI_GATEWAY_API_KEY: "test-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_PERMISSION_MODE: "ask",
          },
        });
        await session.waitForComposer(15_000);
        await session.sendText("keep this turn");
        await session.waitForReplyAndTurnEnd("completed reply stays on screen", 10_000);
        process.kill(session.processPid(), "SIGTERM");
        expect(await waitForCondition(() => session!.paneStatus().dead, 10_000)).toBe(true);
        expect(session.paneStatus().status).toBe(143);
        const finalPane = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
        expect(finalPane).toContain("SHELL-ABOVE-SIGNAL");
        expect(finalPane).toContain("keep this turn");
        expect(finalPane).toContain("completed reply stays on screen");
        expect(finalPane).toContain("Resume this session with:");
        expect(finalPane).toMatch(/fx --resume \S+/);
        expect(finalPane).not.toContain(`ask · ${FAKE_GATEWAY_MODEL}`);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "Ctrl+O SIGTERM leaves alternate screen, clears stale footer, and prints resume hint",
    async () => {
      const home = createIsolatedTestHome();
      const gateway = startDynamicFakeGateway(() =>
        fakeGatewayFinalText("reply before full transcript"),
      );
      try {
        session = await TmuxSession.create({
          width: 90,
          height: 26,
          remainOnExit: true,
          stderrPath: join(home, "ctrlo-sigterm-stderr.log"),
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            AI_GATEWAY_API_KEY: "test-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_PERMISSION_MODE: "ask",
          },
        });
        await session.waitForComposer(15_000);
        await session.sendText("show full transcript");
        await session.waitForReplyAndTurnEnd("reply before full transcript", 10_000);
        await session.sendKeys("C-o");
        await session.waitForText("esc close", 10_000);
        process.kill(session.processPid(), "SIGTERM");
        expect(await waitForCondition(() => session!.paneStatus().dead, 10_000)).toBe(true);
        expect(session.paneStatus().status).toBe(143);
        const finalPane = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
        expect(finalPane).toContain("reply before full transcript");
        expect(finalPane).toContain("Resume this session with:");
        expect(finalPane).not.toContain(`ask · ${FAKE_GATEWAY_MODEL}`);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
      }
    },
    TIMEOUT,
  );

  test(
    "full-screen file approval SIGTERM clears stale Working row and footer and prints resume hint",
    async () => {
      const home = createIsolatedTestHome();
      const ws = mkdtempSync(join(tmpdir(), "fx-sig-edit-"));
      writeFileSync(join(ws, "notes.txt"), "alpha\nbeta\ngamma\n");
      const gateway = startDynamicFakeGateway(() =>
        fakeGatewayToolCall("call_sig_edit_1", "edit_file", {
          path: "notes.txt",
          old_string: "beta",
          new_string: "BETA",
        }),
      );
      try {
        session = await TmuxSession.create({
          cwd: ws,
          width: 90,
          height: 26,
          remainOnExit: true,
          stderrPath: join(home, "fileappr-sigterm-stderr.log"),
          env: {
            HOME: home,
            FX_AUTO_UPGRADE: "0",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            AI_GATEWAY_API_KEY: "test-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_PERMISSION_MODE: "ask",
          },
        });
        await session.waitForComposer(15_000);
        await session.sendText("edit notes.txt");
        await session.waitForText("Apply this change", 10_000);
        process.kill(session.processPid(), "SIGTERM");
        expect(await waitForCondition(() => session!.paneStatus().dead, 10_000)).toBe(true);
        expect(session.paneStatus().status).toBe(143);
        const finalPane = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
        expect(finalPane).toContain("edit notes.txt");
        expect(finalPane).toContain("Resume this session with:");
        expect(finalPane).not.toContain("Working");
        expect(finalPane).not.toContain(`ask · ${FAKE_GATEWAY_MODEL}`);
      } finally {
        if (session) {
          await session.kill();
          session = null;
        }
        gateway.stop();
        cleanupIsolatedTestHome(home);
        rmSync(ws, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "SIGTERM right after resize during streaming or file approval clears stale Generating and Working rows",
    async () => {
      // 1. Streaming + resize 80x24 -> 54x12 + immediate SIGTERM.
      {
        const home = createIsolatedTestHome();
        const encoder = new TextEncoder();
        let closeStream: (() => void) | null = null;
        const gateway = startDynamicFakeGateway(() => {
          const body = new ReadableStream<Uint8Array>({
            start(controller) {
              const payload = JSON.stringify({
                type: "text-delta",
                id: "rz_stream_1",
                delta: "resize stream line 01\nresize stream line 02\nresize stream line 03\n",
              });
              controller.enqueue(encoder.encode(`data: ${payload}\n\n`));
              closeStream = () => {
                try { controller.close(); } catch {}
              };
            },
          });
          return new Response(body, {
            status: 200,
            headers: { "content-type": "text/event-stream", "cache-control": "no-cache" },
          });
        });
        try {
          session = await TmuxSession.create({
            width: 80,
            height: 24,
            remainOnExit: true,
            stderrPath: join(home, "stream-rz-stderr.log"),
            env: {
              HOME: home,
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_SKIP_ONBOARDING: "1",
              AI_GATEWAY_API_KEY: "test-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_PERMISSION_MODE: "ask",
            },
          });
          await session.waitForComposer(15_000);
          await session.sendText("stream before resize");
          await session.waitForText("resize stream line 03", 10_000);
          await session.resizeWindow(54, 12, 0);
          process.kill(session.processPid(), "SIGTERM");
          expect(await waitForCondition(() => session!.paneStatus().dead, 10_000)).toBe(true);
          expect(session.paneStatus().status).toBe(143);
          const finalPane = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
          expect(finalPane).toContain("Resume this session with:");
          expect(finalPane).not.toContain("Generating");
          expect(finalPane).not.toContain(`ask · ${FAKE_GATEWAY_MODEL}`);
        } finally {
          closeStream?.();
          if (session) {
            await session.kill();
            session = null;
          }
          gateway.stop();
          cleanupIsolatedTestHome(home);
        }
      }

      // 2. Full-screen file approval + resize 80x24 -> 54x12 + SIGTERM after alt-screen resize.
      {
        const home = createIsolatedTestHome();
        const ws = mkdtempSync(join(tmpdir(), "fx-sig-rz-edit-"));
        writeFileSync(join(ws, "notes.txt"), "alpha\nbeta\ngamma\n");
        const gateway = startDynamicFakeGateway(() =>
          fakeGatewayToolCall("call_sig_rz_edit_1", "edit_file", {
            path: "notes.txt",
            old_string: "beta",
            new_string: "BETA",
          }),
        );
        try {
          session = await TmuxSession.create({
            cwd: ws,
            width: 80,
            height: 24,
            remainOnExit: true,
            stderrPath: join(home, "fileappr-rz-stderr.log"),
            env: {
              HOME: home,
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_SKIP_ONBOARDING: "1",
              AI_GATEWAY_API_KEY: "test-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_PERMISSION_MODE: "ask",
            },
          });
          await session.waitForComposer(15_000);
          await session.sendText("edit after resize");
          await session.waitForText("Apply this change", 10_000);
          await session.resizeWindow(54, 12, 300);
          process.kill(session.processPid(), "SIGTERM");
          expect(await waitForCondition(() => session!.paneStatus().dead, 10_000)).toBe(true);
          expect(session.paneStatus().status).toBe(143);
          const finalPane = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
          expect(finalPane).toContain("Resume this session with:");
          expect(finalPane).not.toContain("Working");
          expect(finalPane).not.toContain(`ask · ${FAKE_GATEWAY_MODEL}`);
        } finally {
          if (session) {
            await session.kill();
            session = null;
          }
          gateway.stop();
          cleanupIsolatedTestHome(home);
          rmSync(ws, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );
});

describe("tui: startup worker loop wakes", () => {
  const MAX_WAKE_LATENCY_MS = 100;
  const TRACE_WAIT_MS = 10_000;
  const SETUP_TIMEOUT_MS = 120_000;
  const CLEANUP_TIMEOUT_MS = 60_000;
  const WAKE_TRACE_SCOPES = "auth,core,keychain,loop,workspace";
  const FILES_PER_DIR = 5;
  const TIER_DIRS = [400, 800, 1_600, 3_000] as const;
  const TIER_MIN_FILES = [
    ...TIER_DIRS.map((dirs) => dirs * FILES_PER_DIR),
    TIER_DIRS.reduce((sum, dirs) => sum + dirs, 0) * FILES_PER_DIR,
  ];
  const CRASH_SIGNALS = new Set(["SIGABRT", "SIGBUS", "SIGFPE", "SIGILL", "SIGSEGV", "SIGTRAP"]);

  let poolRoot = "";
  let emptyWorkspace = "";
  let workspaces: string[] = [];
  let warmHomes: string[] = [];
  let modelsDelayMs = 0;
  let gateway: ReturnType<typeof startDynamicFakeGateway> | null = null;
  let runSeq = 0;

  function mulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
      mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
      return ((mixed ^ (mixed >>> 14)) >>> 0) / 4_294_967_296;
    };
  }

  function readTraceText(tracePath: string): string {
    return existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
  }

  function traceTimestamps(trace: string, pattern: RegExp): number[] {
    const out: number[] = [];
    for (const line of trace.split("\n")) {
      if (!pattern.test(line)) continue;
      const match = /^(\d+)\s/.exec(line);
      if (match) out.push(Number(match[1]));
    }
    return out;
  }

  function fileIndexDeltas(trace: string): Array<{ generation: number; deltaMs: number; count: number | null; fromCache: boolean }> {
    const ready = new Map<number, number>();
    const joined = new Map<number, number>();
    const adopted = new Map<number, { count: number; fromCache: boolean }>();
    for (const line of trace.split("\n")) {
      const tsMatch = /^(\d+)\s/.exec(line);
      if (!tsMatch) continue;
      const ts = Number(tsMatch[1]);
      const readyMatch = /file index generation ready generation=(\d+)/.exec(line);
      if (readyMatch) ready.set(Number(readyMatch[1]), ts);
      const joinedMatch = /file index generation joined generation=(\d+)/.exec(line);
      if (joinedMatch) joined.set(Number(joinedMatch[1]), ts);
      const adoptedMatch = /file index generation adopted generation=(\d+)\s+count=(\d+)\s+from_cache=(true|false)/.exec(line);
      if (adoptedMatch) {
        adopted.set(Number(adoptedMatch[1]), {
          count: Number(adoptedMatch[2]),
          fromCache: adoptedMatch[3] === "true",
        });
      }
    }
    return [...joined.entries()]
      .sort((a, b) => a[0] - b[0])
      .map(([generation, joinedAt]) => {
        const readyAt = ready.get(generation);
        if (readyAt === undefined) {
          throw new Error(`missing ready timestamp for file index generation ${generation}\n${trace}`);
        }
        const entry = adopted.get(generation);
        return {
          generation,
          deltaMs: joinedAt - readyAt,
          count: entry?.count ?? null,
          fromCache: entry?.fromCache ?? false,
        };
      });
  }

  async function launchAndWaitTrace(
    cwd: string,
    env: Record<string, string>,
    ready: (trace: string) => boolean,
    label: string,
  ): Promise<{ tracePath: string; trace: string }> {
    const dir = join(poolRoot, `run-${++runSeq}`);
    const ptyDir = join(dir, "pty");
    const tracePath = join(dir, "trace.log");
    mkdirSync(ptyDir, { recursive: true });
    let pty: PtySession | null = null;
    try {
      pty = await PtySession.launch({
        bin: FX_BIN,
        cwd,
        dir: ptyDir,
        env: { ...env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: WAKE_TRACE_SCOPES },
      });
      const matched = await waitForCondition(() => ready(readTraceText(tracePath)), TRACE_WAIT_MS, 5);
      const trace = readTraceText(tracePath);
      if (!matched) {
        throw new Error(`${label}: expected trace event did not appear within ${TRACE_WAIT_MS} ms (${tracePath})\n${trace}`);
      }
      try {
        process.kill(pty.pid, "SIGINT");
      } catch {
        // Process already exited before SIGINT.
      }
      const exited = await pty.waitForExit(2_000);
      expect(exited, `${label}: fx did not exit after SIGINT (${tracePath})`).not.toBeNull();
      if (exited?.signal !== null && exited?.signal !== undefined) {
        expect(CRASH_SIGNALS.has(exited.signal), `${label}: crashed with ${exited.signal} (${tracePath})`).toBe(false);
        expect(exited.signal).toBe("SIGINT");
      } else {
        expect(
          exited?.code === 0 || exited?.code === 130,
          `${label}: unexpected exit code ${exited?.code} (${tracePath})\n${trace}`,
        ).toBe(true);
      }
      return { tracePath, trace };
    } finally {
      if (pty) await pty.dispose();
    }
  }

  function fileIndexEnv(home: string): Record<string, string> {
    return {
      HOME: home,
      PATH: "/usr/bin:/bin",
      TERM: "xterm-256color",
      NO_COLOR: "1",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      AI_GATEWAY_API_KEY: "test-key",
      FX_GATEWAY_BASE_URL: gateway!.baseUrl,
    };
  }

  function startupCredentialEnv(home: string): Record<string, string> {
    return {
      HOME: home,
      USER: "fx-e2e-empty",
      PATH: "/usr/bin:/bin",
      TERM: "xterm-256color",
      NO_COLOR: "1",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway!.baseUrl,
    };
  }

  function assertFileIndexAdopted(trace: string, minCount: number, label: string, tracePath: string): void {
    const deltas = fileIndexDeltas(trace);
    expect(deltas.length, `${label}: no joined file index generation (${tracePath})\n${trace}`).toBeGreaterThan(0);
    expect(trace, `${label}: missing file index adoption (${tracePath})\n${trace}`).toContain(
      "file index generation adopted",
    );
    for (const entry of deltas) {
      expect(
        entry.count,
        `${label}: generation=${entry.generation} missing adopted count (${tracePath})\n${trace}`,
      ).not.toBeNull();
      expect(
        entry.count!,
        `${label}: generation=${entry.generation} adopted count ${entry.count} < ${minCount} (${tracePath})\n${trace}`,
      ).toBeGreaterThanOrEqual(minCount);
      expect(
        entry.deltaMs,
        `${label}: generation=${entry.generation} from_cache=${entry.fromCache} wake latency ${entry.deltaMs} ms >= ${MAX_WAKE_LATENCY_MS} ms (${tracePath})\n${trace}`,
      ).toBeLessThan(MAX_WAKE_LATENCY_MS);
    }
  }

  function assertStartupCredentialSettled(trace: string, label: string, tracePath: string): void {
    expect(trace, `${label}: startup credential was not deferred (${tracePath})\n${trace}`).toContain(
      "model_cache_warmup_deferred reason=startup_credential_pending",
    );
    const settled = traceTimestamps(trace, /\[auth\] startup credential settled\b/);
    expect(settled.length, `${label}: missing settled event (${tracePath})\n${trace}`).toBeGreaterThan(0);
    const settledAt = settled[0]!;
    const keychainEnds = traceTimestamps(trace, /\[keychain\] load failed\b/).filter(
      (ts) => ts <= settledAt,
    );
    expect(keychainEnds.length, `${label}: missing keychain completion before settlement (${tracePath})\n${trace}`).toBeGreaterThan(0);
    const deltaMs = settledAt - keychainEnds.at(-1)!;
    expect(
      deltaMs,
      `${label}: startup credential wake latency ${deltaMs} ms >= ${MAX_WAKE_LATENCY_MS} ms (${tracePath})\n${trace}`,
    ).toBeLessThan(MAX_WAKE_LATENCY_MS);
  }

  function allExpectedGenerationsAdopted(trace: string): boolean {
    if (!trace.includes("file index generation adopted generation=1")) return false;
    if (/file index generation adopted generation=1\b.*from_cache=true/.test(trace)) {
      return trace.includes("file index generation adopted generation=2");
    }
    return true;
  }

  beforeAll(() => {
    poolRoot = realpathSync(mkdtempSync(join(tmpdir(), "fx-e2e-wake-loop-")));
    emptyWorkspace = join(poolRoot, "empty");
    mkdirSync(emptyWorkspace, { recursive: true });
    const allRoot = join(poolRoot, "all");
    workspaces = [];
    for (let t = 0; t < TIER_DIRS.length; t++) {
      const tierDir = join(allRoot, `t${t}`);
      for (let d = 0; d < TIER_DIRS[t]!; d++) {
        const sub = join(tierDir, `d${d}`);
        mkdirSync(sub, { recursive: true });
        for (let f = 0; f < FILES_PER_DIR; f++) {
          closeSync(openSync(join(sub, `f${f}.txt`), "w"));
        }
      }
      workspaces.push(tierDir);
    }
    workspaces.push(allRoot);
    warmHomes = workspaces.map((_, i) => {
      const dir = join(poolRoot, `warm-home-${i}`);
      mkdirSync(dir, { recursive: true });
      return dir;
    });
    gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("ok"), {
      models: async () => {
        if (modelsDelayMs > 0) await Bun.sleep(modelsDelayMs);
        return [];
      },
    });
  }, SETUP_TIMEOUT_MS);

  afterAll(() => {
    gateway?.stop();
    gateway = null;
    if (poolRoot) rmSync(poolRoot, { recursive: true, force: true });
  }, CLEANUP_TIMEOUT_MS);

  test(
    "file index completion wakes the idle loop promptly with zero stdin",
    async () => {
      modelsDelayMs = 0;
      const home = join(poolRoot, `cold-fi-${++runSeq}`);
      mkdirSync(home, { recursive: true });
      const { tracePath, trace } = await launchAndWaitTrace(
        workspaces[3]!, // 15,000 files at 5 files/dir
        fileIndexEnv(home),
        (text) => text.includes("file index generation adopted"),
        "file_index_single",
      );
      assertFileIndexAdopted(trace, TIER_MIN_FILES[3]!, "file_index_single", tracePath);
    },
    TIMEOUT,
  );

  test.skipIf(process.platform !== "darwin")(
    "startup credential completion wakes the idle loop promptly on macOS",
    async () => {
      modelsDelayMs = 0;
      const home = join(poolRoot, `cold-sc-${++runSeq}`);
      mkdirSync(home, { recursive: true });
      const { tracePath, trace } = await launchAndWaitTrace(
        emptyWorkspace,
        startupCredentialEnv(home),
        (text) => text.includes("startup credential settled"),
        "startup_credential_single",
      );
      assertStartupCredentialSettled(trace, "startup_credential_single", tracePath);
    },
    TIMEOUT,
  );

  test(
    "seeded startup worker trials avoid idle-poll stalls across 20 runs",
    async () => {
      const rand = mulberry32(0x5f3759df);
      const delays = [0, 5, 15, 30] as const;

      for (let trial = 0; trial < 20; trial++) {
        const tier = Math.floor(rand() * workspaces.length);
        const warm = rand() >= 0.5;
        modelsDelayMs = delays[Math.floor(rand() * delays.length)]!;
        const home = warm ? warmHomes[tier]! : join(poolRoot, `fuzz-fi-${trial}-${++runSeq}`);
        if (!warm) mkdirSync(home, { recursive: true });
        const label = `file_index_fuzz[${trial}] tier=${tier} warm=${warm} delay=${modelsDelayMs}`;
        const { tracePath, trace } = await launchAndWaitTrace(
          workspaces[tier]!,
          fileIndexEnv(home),
          allExpectedGenerationsAdopted,
          label,
        );
        assertFileIndexAdopted(trace, TIER_MIN_FILES[tier]!, label, tracePath);
      }

      if (process.platform === "darwin") {
        for (let trial = 0; trial < 20; trial++) {
          modelsDelayMs = delays[Math.floor(rand() * delays.length)]!;
          const home = join(poolRoot, `fuzz-sc-${trial}-${++runSeq}`);
          mkdirSync(home, { recursive: true });
          const label = `startup_credential_fuzz[${trial}] delay=${modelsDelayMs}`;
          const { tracePath, trace } = await launchAndWaitTrace(
            emptyWorkspace,
            startupCredentialEnv(home),
            (text) => text.includes("startup credential settled"),
            label,
          );
          assertStartupCredentialSettled(trace, label, tracePath);
        }
      }
    },
    SETUP_TIMEOUT_MS,
  );
});
