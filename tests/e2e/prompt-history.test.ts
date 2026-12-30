import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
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
import { FX_BIN } from "../evals/eval-helpers";
import { rootSessionIds, savedText } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  HELP_COMMAND_COUNT,
  FAKE_GATEWAY_MODEL,
  hasEmptyComposer,
  isComposerLine,
  lastComposerLine,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
const REJECTED_GATEWAY_AUTH = {
  AI_GATEWAY_API_KEY: "e2e-placeholder",
  VERCEL_OIDC_TOKEN: "",
  NO_COLOR: "1",
};

const serialTest = test.serial;

function rejectedGatewayEnv(
  home: string,
  gateway: ReturnType<typeof startDynamicFakeGateway>,
) {
  return {
    ...REJECTED_GATEWAY_AUTH,
    HOME: home,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
  };
}

function currentComposerLine(pane: string): string {
  return lastComposerLine(pane) ?? "";
}

function slashMenuRows(pane: string): string[] {
  return pane.split("\n").filter((line) =>
    !isComposerLine(line) && line.trimStart().startsWith("/")
  );
}

async function disablePromptHistory(
  session: TmuxSession,
  settingsPath: string,
): Promise<void> {
  await session.sendText("/settings");
  await session.waitForText("←→ change", TIMEOUT);
  await session.sendLiteral("prompt history");
  await session.waitForPane(
    (pane) => pane.includes("Prompt history") && !pane.includes("Status line context"),
    TIMEOUT,
  );
  await session.sendKeys("Left");
  const deadline = Date.now() + TIMEOUT;
  let enabled: unknown;
  while (Date.now() < deadline) {
    if (existsSync(settingsPath)) {
      enabled = JSON.parse(readFileSync(settingsPath, "utf8")).prompt_history?.enabled;
      if (enabled === false) break;
    }
    await Bun.sleep(25);
  }
  if (enabled !== false) throw new Error("Timed out disabling prompt history");
  await session.sendKeys("Escape");
  await session.waitForPane(
    (pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"),
    TIMEOUT,
  );
}

describe.skipIf(!tmuxAvailable())("prompt history", () => {
  let session: TmuxSession | null = null;
  let secondSession: TmuxSession | null = null;
  let gateway: ReturnType<typeof startDynamicFakeGateway> | null = null;

  afterEach(async () => {
    await session?.kill();
    session = null;
    await secondSession?.kill();
    secondSession = null;
    gateway?.stop();
    gateway = null;
  });

  serialTest(
    "accepted prompts and slash commands survive restart",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        gateway = startDynamicFakeGateway(() =>
          new Response(JSON.stringify({ error: { message: "rejected" } }), {
            status: 401,
            headers: { "content-type": "application/json" },
          })
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: rejectedGatewayEnv(home, gateway),
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("PLAN10_PROMPT_HISTORY_SENTINEL");
        await session.waitForText("HTTP 401", TIMEOUT);
        await session.sendText("/help");
        await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, TIMEOUT);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("enter open"), TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const historyPath = join(home, ".fx", "history.jsonl");
        const history = readFileSync(historyPath, "utf8");
        expect(history).toContain("PLAN10_PROMPT_HISTORY_SENTINEL");
        expect(history).toContain("/help");
        expect(history).toContain("/quit");

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: rejectedGatewayEnv(home, gateway),
        });
        await session.waitForText("Run /help", TIMEOUT);

        await session.sendLiteral("/");
        await session.waitForPane((current) => slashMenuRows(current).length > 0, TIMEOUT);
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        await session.sendKeys("Up");
        let pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/quit"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/quit");
        expect(slashMenuRows(pane)).toEqual([]);

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/help"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/help");
        expect(slashMenuRows(pane)).toEqual([]);

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("PLAN10_PROMPT_HISTORY_SENTINEL"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("PLAN10_PROMPT_HISTORY_SENTINEL");

        await session.sendKeys("Down");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/help"),
          TIMEOUT,
        );
        expect(slashMenuRows(pane)).toEqual([]);

        await session.sendKeys("BSpace");
        pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("/hel") &&
            slashMenuRows(current).length > 0,
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/hel");
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        expect(session.isAlive()).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "read-only prompt-history bootstrap does not create state in an unwritable home",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-no-create-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        chmodSync(home, 0o500);

        try {
          session = await TmuxSession.create({
            cwd: realpathSync(workspace),
            env: {
              ...REJECTED_GATEWAY_AUTH,
              HOME: realpathSync(home),
            },
          });
          await session.waitForText("Run /help", TIMEOUT);
          expect(existsSync(join(home, ".fx"))).toBe(false);
        } finally {
          chmodSync(home, 0o700);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  serialTest(
    "recording can be disabled from settings",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-scope-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        mkdirSync(home);
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        gateway = startDynamicFakeGateway(() =>
          new Response(JSON.stringify({ error: { message: "rejected" } }), {
            status: 401,
            headers: { "content-type": "application/json" },
          })
        );

        for (const [workspace, prompt] of [
          [workspaceA, "PLAN10_HISTORY_WORKSPACE_A"],
          [workspaceB, "PLAN10_HISTORY_WORKSPACE_B"],
        ] as const) {
          session = await TmuxSession.create({
            cwd: realpathSync(workspace),
            env: rejectedGatewayEnv(home, gateway),
          });
          await session.waitForText("Run /help", TIMEOUT);
          await session.sendText(prompt);
          await session.waitForText("HTTP 401", TIMEOUT);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;
        }

        const historyPath = join(home, ".fx", "history.jsonl");
        expect(readFileSync(historyPath, "utf8")).toContain(
          "PLAN10_HISTORY_WORKSPACE_A",
        );
        expect(readFileSync(historyPath, "utf8")).toContain(
          "PLAN10_HISTORY_WORKSPACE_B",
        );

        session = await TmuxSession.create({
          cwd: realpathSync(workspaceA),
          env: rejectedGatewayEnv(home, gateway),
        });
        await session.waitForText("Run /help", TIMEOUT);
        await disablePromptHistory(session, join(home, ".fx", "settings.json"));
        await session.sendText("PLAN10_HISTORY_DISABLED");
        await session.waitForText("HTTP 401", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendKeys("Up");
        let recalled = await session.waitForPane(
          (pane) => {
            const composer = currentComposerLine(pane);
            return (
              composer.includes("/settings") ||
              composer.includes("PLAN10_HISTORY_DISABLED")
            );
          },
          TIMEOUT,
        );
        let composer = currentComposerLine(recalled);
        expect(composer).not.toContain("PLAN10_HISTORY_DISABLED");
        expect(composer).toContain("/settings");

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        recalled = await session.waitForPane(
          (pane) => {
            const current = currentComposerLine(pane);
            return (
              current.includes("/quit") ||
              current.includes("PLAN10_HISTORY_DISABLED")
            );
          },
          TIMEOUT,
        );
        composer = currentComposerLine(recalled);
        expect(composer).not.toContain("PLAN10_HISTORY_DISABLED");
        expect(composer).toContain("/quit");

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        recalled = await session.waitForPane(
          (pane) => {
            const current = currentComposerLine(pane);
            return (
              current.includes("PLAN10_HISTORY_WORKSPACE_A") ||
              current.includes("PLAN10_HISTORY_DISABLED")
            );
          },
          TIMEOUT,
        );
        composer = currentComposerLine(recalled);
        expect(composer).not.toContain("PLAN10_HISTORY_DISABLED");
        expect(composer).toContain("PLAN10_HISTORY_WORKSPACE_A");
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.kill();
        session = null;

        const history = readFileSync(historyPath, "utf8");
        expect(history).toContain("PLAN10_HISTORY_WORKSPACE_A");
        expect(history).toContain("PLAN10_HISTORY_WORKSPACE_B");
        expect(history).toContain("/settings");
        expect(history).not.toContain("PLAN10_HISTORY_DISABLED");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  serialTest(
    "startup scans beyond one mebibyte of newer interleaved workspace records",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-large-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);

        const records: string[] = [];
        for (let index = 0; index < 100; index += 1) {
          records.push(JSON.stringify({
            schema_version: 1,
            timestamp_ms: index,
            workspace_root: workspaceARoot,
            text: `PLAN10_HISTORY_KEPT_${index.toString().padStart(3, "0")}`,
          }));
        }
        const filler = "x".repeat(2048);
        for (let index = 0; records.join("\n").length < 1_200 * 1024; index += 1) {
          records.push(JSON.stringify({
            schema_version: 1,
            timestamp_ms: 1000 + index,
            workspace_root: workspaceBRoot,
            text: filler,
          }));
        }
        writeFileSync(
          join(home, ".fx", "history.jsonl"),
          records.join("\n") + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(home, ".fx", "sessions"), "blocked\n", {
          mode: 0o600,
        });

        session = await TmuxSession.create({
          cwd: workspaceARoot,
          env: {
            ...REJECTED_GATEWAY_AUTH,
            HOME: home,
          },
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendKeys("Up");
        const pane = await session.waitForText("PLAN10_HISTORY_KEPT_099", TIMEOUT);
        expect(pane).toContain("PLAN10_HISTORY_KEPT_099");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "resuming a session recalls only that session's prompts and slash commands",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-session-resume-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        gateway = startDynamicFakeGateway((raw) => {
          if (raw.includes("PROMPT_FROM_TAB_ONE")) return fakeGatewayFinalText("REPLY_FROM_TAB_ONE");
          if (raw.includes("PROMPT_FROM_TAB_TWO")) return fakeGatewayFinalText("REPLY_FROM_TAB_TWO");
          return fakeGatewayFinalText("UNEXPECTED_REPLY");
        });

        const baseEnv = (traceName: string) => ({
          ...rejectedGatewayEnv(home, gateway!),
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_SOUND: "0",
          FX_TRACE_LOG: join(root, traceName),
          FX_TRACE_SCOPES: "prompt_history,session,input",
        });

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: baseEnv("tab1.trace"),
        });
        await session.waitForText("Run /help", TIMEOUT);

        secondSession = await TmuxSession.create({
          cwd: workspaceRoot,
          env: baseEnv("tab2.trace"),
        });
        await secondSession.waitForText("Run /help", TIMEOUT);

        await session.sendText("PROMPT_FROM_TAB_ONE");
        await session.waitForReplyAndTurnEnd("REPLY_FROM_TAB_ONE", TIMEOUT);
        await session.sendText("/help");
        await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, TIMEOUT);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("enter open") && hasEmptyComposer(pane), TIMEOUT);

        await secondSession.sendText("PROMPT_FROM_TAB_TWO");
        await secondSession.waitForReplyAndTurnEnd("REPLY_FROM_TAB_TWO", TIMEOUT);

        // Live tab 1 recalls only its own history.
        await session.sendKeys("Up");
        let pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/help") || currentComposerLine(current).includes("PROMPT_FROM_TAB_TWO"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/help");
        await session.sendKeys("Up");
        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("PROMPT_FROM_TAB_ONE") || currentComposerLine(current).includes("PROMPT_FROM_TAB_TWO"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("PROMPT_FROM_TAB_ONE");
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        const ids = rootSessionIds(home);
        const sessionOneId = ids.find((id) => savedText(home, id).includes("PROMPT_FROM_TAB_ONE"));
        const sessionTwoId = ids.find((id) => savedText(home, id).includes("PROMPT_FROM_TAB_TWO"));
        expect(sessionOneId).toBeDefined();
        expect(sessionTwoId).toBeDefined();
        expect(sessionOneId).not.toBe(sessionTwoId);

        // Close tab 1 and resume it by ID while tab 2 stays open.
        await session.kill();
        session = null;

        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(sessionOneId!)}`,
          cwd: workspaceRoot,
          env: baseEnv("tab1-resumed.trace"),
        });
        await session.waitForText("REPLY_FROM_TAB_ONE", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("/help") ||
            currentComposerLine(current).includes("PROMPT_FROM_TAB_ONE") ||
            currentComposerLine(current).includes("PROMPT_FROM_TAB_TWO"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).not.toContain("PROMPT_FROM_TAB_TWO");
        expect(currentComposerLine(pane)).toContain("/help");

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("PROMPT_FROM_TAB_ONE") ||
            currentComposerLine(current).includes("PROMPT_FROM_TAB_TWO"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).not.toContain("PROMPT_FROM_TAB_TWO");
        expect(currentComposerLine(pane)).toContain("PROMPT_FROM_TAB_ONE");

        // Pressing Up past the oldest entry keeps session 1's oldest prompt
        // (verified deterministically by pressing End + Down back to /help).
        await session.sendKeys("Up");
        await session.sendKeys("Up");
        await session.sendKeys("End");
        await session.sendKeys("Down");
        pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("/help") ||
            currentComposerLine(current).includes("PROMPT_FROM_TAB_TWO"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/help");
        expect(currentComposerLine(pane)).not.toContain("PROMPT_FROM_TAB_TWO");

        const historyLines = readFileSync(join(home, ".fx", "history.jsonl"), "utf8")
          .trim()
          .split("\n")
          .map((line) => JSON.parse(line));
        expect(historyLines).toContainEqual(expect.objectContaining({
          workspace_root: workspaceRoot,
          session_id: sessionOneId,
          text: "PROMPT_FROM_TAB_ONE",
        }));
        expect(historyLines).toContainEqual(expect.objectContaining({
          workspace_root: workspaceRoot,
          session_id: sessionOneId,
          text: "/help",
        }));
        expect(historyLines).toContainEqual(expect.objectContaining({
          workspace_root: workspaceRoot,
          session_id: sessionTwoId,
          text: "PROMPT_FROM_TAB_TWO",
        }));
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  serialTest(
    "/resume picker switches prompt history to the picked session",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-picker-resume-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        gateway = startDynamicFakeGateway((raw) => {
          if (raw.includes("PICKER_PROMPT_ONE")) return fakeGatewayFinalText("PICKER_REPLY_ONE");
          if (raw.includes("PICKER_PROMPT_TWO")) return fakeGatewayFinalText("PICKER_REPLY_TWO");
          return fakeGatewayFinalText("UNEXPECTED_REPLY");
        });

        const baseEnv = (traceName: string) => ({
          ...rejectedGatewayEnv(home, gateway!),
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_SOUND: "0",
          FX_TRACE_LOG: join(root, traceName),
          FX_TRACE_SCOPES: "prompt_history,session,input",
        });

        session = await TmuxSession.create({ cwd: workspaceRoot, env: baseEnv("s1.trace") });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("PICKER_PROMPT_ONE");
        await session.waitForReplyAndTurnEnd("PICKER_REPLY_ONE", TIMEOUT);
        await session.kill();
        session = null;

        session = await TmuxSession.create({ cwd: workspaceRoot, env: baseEnv("s2.trace") });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("PICKER_PROMPT_TWO");
        await session.waitForReplyAndTurnEnd("PICKER_REPLY_TWO", TIMEOUT);

        await session.sendText("/resume");
        await session.waitForText("PICKER_PROMPT_ONE", TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("PICKER_REPLY_ONE", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        await session.sendKeys("Up");
        const pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("PICKER_PROMPT_ONE") ||
            currentComposerLine(current).includes("PICKER_PROMPT_TWO") ||
            currentComposerLine(current).includes("/resume"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("PICKER_PROMPT_ONE");
        expect(currentComposerLine(pane)).not.toContain("PICKER_PROMPT_TWO");
        expect(currentComposerLine(pane)).not.toContain("/resume");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  serialTest(
    "resuming a legacy session without session_id entries falls back to its saved user turns",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-legacy-resume-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        gateway = startDynamicFakeGateway((raw) => {
          if (raw.includes("LEGACY_PROMPT_ONE")) return fakeGatewayFinalText("LEGACY_REPLY_ONE");
          if (raw.includes("LEGACY_PROMPT_TWO")) return fakeGatewayFinalText("LEGACY_REPLY_TWO");
          return fakeGatewayFinalText("UNEXPECTED_REPLY");
        });

        const baseEnv = (traceName: string) => ({
          ...rejectedGatewayEnv(home, gateway!),
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_SOUND: "0",
          FX_TRACE_LOG: join(root, traceName),
          FX_TRACE_SCOPES: "prompt_history,session,input",
        });

        session = await TmuxSession.create({ cwd: workspaceRoot, env: baseEnv("legacy1.trace") });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("LEGACY_PROMPT_ONE");
        await session.waitForReplyAndTurnEnd("LEGACY_REPLY_ONE", TIMEOUT);
        await session.kill();
        session = null;

        session = await TmuxSession.create({ cwd: workspaceRoot, env: baseEnv("legacy2.trace") });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("LEGACY_PROMPT_TWO");
        await session.waitForReplyAndTurnEnd("LEGACY_REPLY_TWO", TIMEOUT);
        await session.kill();
        session = null;

        const ids = rootSessionIds(home);
        const sessionOneId = ids.find((id) => savedText(home, id).includes("LEGACY_PROMPT_ONE"));
        expect(sessionOneId).toBeDefined();

        // Replace history.jsonl with legacy 4-field records (no session_id).
        writeFileSync(
          join(home, ".fx", "history.jsonl"),
          [
            JSON.stringify({ schema_version: 1, timestamp_ms: 1, workspace_root: workspaceRoot, text: "LEGACY_PROMPT_ONE" }),
            JSON.stringify({ schema_version: 1, timestamp_ms: 2, workspace_root: workspaceRoot, text: "LEGACY_PROMPT_TWO" }),
          ].join("\n") + "\n",
          { mode: 0o600 },
        );

        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(sessionOneId!)}`,
          cwd: workspaceRoot,
          env: baseEnv("legacy1-resumed.trace"),
        });
        await session.waitForText("LEGACY_REPLY_ONE", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        await session.sendKeys("Up");
        const pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("LEGACY_PROMPT_ONE") ||
            currentComposerLine(current).includes("LEGACY_PROMPT_TWO"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("LEGACY_PROMPT_ONE");
        expect(currentComposerLine(pane)).not.toContain("LEGACY_PROMPT_TWO");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );
});
