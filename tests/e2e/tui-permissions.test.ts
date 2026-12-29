import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText as finalText,
  fakeGatewayPermissionDecision,
  fakeGatewaySse,
  fakeGatewayToolCall as toolCall,
  type FakeGatewayResponse,
  isVolatileTokenStatusRow,
  startDynamicFakeGateway,
  startFakeGateway as startGateway,
  TmuxSession,
  nonRepeatingText,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";
import { findActiveFileApprovalBlock } from "./tui-render-assertions";
import { NONBLOCKING_TTY, stopBusyReader } from "./busy-terminal";
import { joinStdout, sequenceOffsets, tapeBytes } from "./render-lab/joined-stdout";
import { readTapeFrames, readWholeStdoutFrames } from "./render-lab/tape";
import { onlySessionId, savedText } from "./saved-sessions";
import { writtenBytesHolding } from "./tape-writes";

const TIMEOUT = 30_000;
const MAXIMUM_WRITE_TIMEOUT = 120_000;
const APPLY_QUESTION = "Apply this change?";
const REVEAL_QUESTION = "Reveal that this file already matches?";

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
  external: string;
};

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
let activeSession: TmuxSession | null = null;

function startFakeGateway(responses: FakeGatewayResponse[]) {
  const gateway = startGateway(responses);
  gateways.push(gateway);
  return gateway;
}

afterEach(async () => {
  if (activeSession) {
    await activeSession.kill();
    activeSession = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) {
    rmSync(root, { recursive: true, force: true });
  }
});

function createIsolatedRoot(): IsolatedRoot {
  const tempRoot = existsSync("/private/tmp") ? "/private/tmp" : tmpdir();
  const root = realpathSync(
    mkdtempSync(join(tempRoot, "fx-file-approval-e2e-")),
  );
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const external = join(root, "external");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(external, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      sandbox: "none",
      permission_mode: "ask",
      permission: {},
    }),
  );
  roots.push(root);
  return {
    root,
    home: realpathSync(home),
    workspace: realpathSync(workspace),
    external: realpathSync(external),
  };
}

function gatewayEnv(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  overrides: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-file-approval-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "ask",
    FX_AUTO_UPGRADE: "0",
    NO_COLOR: "1",
    ...overrides,
  };
}

async function launch(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  size: { width?: number; height?: number } = {},
  envOverrides: Record<string, string | undefined> = {},
) {
  const stderrPath = join(root.root, "stderr.log");
  writeFileSync(stderrPath, "");
  activeSession = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd: root.workspace,
    env: gatewayEnv(root, gateway, envOverrides),
    stderrPath,
    width: size.width ?? 120,
    height: size.height ?? 40,
  });
  await activeSession.waitForComposer(TIMEOUT);
  return { session: activeSession, stderrPath };
}

function fileHash(path: string): string | null {
  if (!existsSync(path)) return null;
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

function expectCleanStderr(path: string) {
  expect(readFileSync(path, "utf8")).toBe("");
}

function expectDiffSentinelOnRail(text: string, sentinel: string) {
  const rows = text.split("\n").filter((row) => row.includes(sentinel));
  expect(rows.length).toBeGreaterThan(0);
  for (const row of rows) expect(row.startsWith("  │")).toBe(true);
}

/// Each row of a `capture-pane -e` capture, as its cells: the character and
/// the SGR background on it, as tmux writes it ("" for the terminal's own).
/// tmux writes only the changes from the cell before, across rows too, so
/// the background carries from one row to the next.
function captureBackgrounds(capture: string): { char: string; bg: string }[][] {
  const rows: { char: string; bg: string }[][] = [];
  let cells: { char: string; bg: string }[] = [];
  let bg = "";
  for (let i = 0; i < capture.length; ) {
    if (capture[i] === "\n") {
      rows.push(cells);
      cells = [];
      i += 1;
      continue;
    }
    if (capture[i] === "\x1b") {
      const sgr = /^\x1b\[([0-9;:]*)m/.exec(capture.slice(i));
      if (sgr) {
        const params = sgr[1] === "" ? ["0"] : sgr[1].split(";");
        for (let k = 0; k < params.length; k++) {
          const head = Number(params[k].split(":")[0] || "0");
          // A color's own parameters follow its 5 or 2.
          const operands = params[k].includes(":") ? 0 : params[k + 1] === "5" ? 2 : params[k + 1] === "2" ? 4 : 0;
          if (head === 0 || head === 49) bg = "";
          else if ((head >= 40 && head <= 47) || (head >= 100 && head <= 107)) bg = String(head);
          else if (head === 48) bg = params.slice(k, k + 1 + operands).join(";");
          if (head === 38 || head === 48 || head === 58) k += operands;
        }
        i += sgr[0].length;
        continue;
      }
      // An OSC, any other CSI, and every other ECMA-35 escape, such as
      // ESC 7 or ESC ( B, go whole, so no byte of one is left as a cell.
      const rest = capture.slice(i);
      const other = /^\x1b\][^\x07\x1b]*(\x07|\x1b\\)/.exec(rest) ??
        /^\x1b\[[0-?]*[ -/]*[@-~]/.exec(rest) ??
        /^\x1b[ -/]*[0-~]/.exec(rest);
      i += other ? other[0].length : 1;
      continue;
    }
    const char = String.fromCodePoint(capture.codePointAt(i)!);
    cells.push({ char, bg });
    i += char.length;
  }
  rows.push(cells);
  return rows;
}

/// The screen clears on the tape, counted over the joined writes, so a clear
/// that two writes split counts once.
async function fullDisplayClearCount(tapePath: string): Promise<number> {
  return sequenceOffsets(joinStdout(await readWholeStdoutFrames(tapePath, TIMEOUT)), "\x1b[2J").length;
}

/// The approval screen closes inside one synchronized update: the update
/// that holds the alternate screen's only leave hides the cursor, restores
/// the modes, and resets the screen when it does, before it ends. Read over
/// the joined writes, so an update the terminal took in two writes reads
/// whole.
async function expectAtomicApprovalExit(tapePath: string, frameStart: number) {
  const stdout = joinStdout((await readWholeStdoutFrames(tapePath, TIMEOUT)).slice(frameStart)).text;
  const restore = "\x1b[?1000l\x1b[?1006l\x1b[?1049l\x1b[?25l";
  const leaves = [...stdout.matchAll(/\x1b\[\?1049l/g)];
  expect(leaves).toHaveLength(1);
  const leaveAt = leaves[0]!.index;
  const syncStart = stdout.lastIndexOf("\x1b[?2026h", leaveAt);
  const syncEnd = stdout.indexOf("\x1b[?2026l", leaveAt);
  expect(syncStart).toBeGreaterThanOrEqual(0);
  expect(syncEnd).toBeGreaterThan(leaveAt);
  // The update is still open at the leave.
  expect(stdout.indexOf("\x1b[?2026l", syncStart)).toBe(syncEnd);
  // A reset after the update's end, before the next update, is outside it.
  const nextBegin = stdout.indexOf("\x1b[?2026h", syncEnd);
  const lateReset = stdout.indexOf("\x1b[0m\x1b[2J\x1b[3J\x1b[H", syncEnd);
  expect(lateReset < 0 || (nextBegin >= 0 && lateReset > nextBegin)).toBe(true);
  const payload = stdout.slice(syncStart, syncEnd + "\x1b[?2026l".length);
  const restoreIndex = payload.indexOf(restore);
  const cursorHide = payload.indexOf("\x1b[?25l");
  const resetClear = payload.indexOf("\x1b[0m\x1b[2J\x1b[3J\x1b[H");
  const end = payload.length - "\x1b[?2026l".length;
  expect(cursorHide).toBeGreaterThan(0);
  if (resetClear >= 0) {
    expect(resetClear).toBeGreaterThan(cursorHide);
    expect(resetClear).toBeGreaterThan(restoreIndex);
  }
  expect(restoreIndex).toBeGreaterThan(0);
  expect(end).toBeGreaterThan(restoreIndex);
  expect(payload.length).toBeGreaterThan(restore.length);
}

/// `text` with each CSI and every other ECMA-35 escape, such as ESC 7 or
/// ESC ( B, left out, so no byte of one is left as text. An OSC's
/// text stays, as it did when only CSI went.
function withoutEscapes(text: string): string {
  return text.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "").replace(/\x1b[ -/]*[0-~]/g, "");
}

test("withoutEscapes leaves no byte of ESC 7 or ESC ( B", () => {
  expect(withoutEscapes("pa01\x1b7pa02\x1b(Bpa03\x1b[1mpa04")).toBe("pa01pa02pa03pa04");
});

test("captureBackgrounds leaves no byte of ESC 7, ESC ( B, or another CSI", () => {
  const rows = captureBackgrounds("\x1b[44mpa\x1b7x\x1b(By\x1b[?25lz\x1b[2 qv\x1b[0mw\n\x1b[41mq");
  expect(rows.map((cells) => cells.map((cell) => cell.char).join(""))).toEqual(["paxyzvw", "q"]);
  expect(rows[0]!.map((cell) => cell.bg)).toEqual(["44", "44", "44", "44", "44", "44", ""]);
  expect(rows[1]!.map((cell) => cell.bg)).toEqual(["41"]);
});

function sessionIdFromHome(root: IsolatedRoot): string {
  return onlySessionId(root.home);
}

type ApprovalIntent = "apply" | "reveal";

// The hint row ("esc cancel") is the approval paint's last row: a large screen
// that a busy terminal cuts after the question has not committed in fx yet, and
// key 1 is blocked (`approval_answer_blocked reason=not_shown`) until the rest
// of the paint lands.
function fileApprovalPaneComplete(
  pane: string,
  question: string,
  required: readonly string[] = [],
): boolean {
  return (
    pane.includes(question) &&
    pane.includes("esc cancel") &&
    required.every((token) => pane.includes(token))
  );
}

test("fileApprovalPaneComplete waits for the approval paint's last row after the question", () => {
  const cutPane = [
    "  Permission needed · Review change   Write · +100  -0",
    "  big.ts  ·  Apply this change?",
    "  ❯ 1  Apply once",
    "    2  Apply + allow workspace file access for this session",
    "    3  Don't apply",
  ].join("\n");
  expect(fileApprovalPaneComplete(cutPane, APPLY_QUESTION)).toBe(false);
  const fullPane = `${cutPane}\n────────────────────────────────────────\n  1–3 choose now    enter confirm    esc cancel`;
  expect(fileApprovalPaneComplete(fullPane, APPLY_QUESTION)).toBe(true);
  expect(fileApprovalPaneComplete(fullPane, APPLY_QUESTION, ["big.ts"])).toBe(true);
  expect(fileApprovalPaneComplete(fullPane, APPLY_QUESTION, ["missing.ts"])).toBe(false);
});

async function waitForFileApproval(
  session: TmuxSession,
  opts: {
    intent?: ApprovalIntent;
    required?: string[];
    timeoutMs?: number;
  } = {},
): Promise<string> {
  const intent = opts.intent ?? "apply";
  const question = intent === "apply" ? APPLY_QUESTION : REVEAL_QUESTION;
  const required = opts.required ?? [];
  await session.waitForPane(
    (pane) => fileApprovalPaneComplete(pane, question, required),
    opts.timeoutMs ?? TIMEOUT,
  );
  const block = findActiveFileApprovalBlock(await session.capturePaneGrid());
  expect(block).not.toBeNull();
  expect(block!.text).toContain(question);
  for (const token of required) expect(block!.text).toContain(token);
  return block!.text;
}

function expectApprovalControls(
  block: string,
  opts: {
    intent?: ApprovalIntent;
    scope: string;
    scrollable?: boolean;
  },
) {
  const intent = opts.intent ?? "apply";
  const verb = intent === "apply" ? "Apply" : "Reveal";
  const denial = intent === "apply" ? "Don't apply" : "Don't reveal";
  const choices = [
    `1  ${verb} once`,
    `2  ${verb} + allow ${opts.scope}`,
    `3  ${denial}`,
  ];
  const choiceRows = choices.map((choice) =>
    block.split("\n").findIndex((row) => row.includes(choice))
  );

  if (!choiceRows.every((row) => row >= 0)) {
    throw new Error(
      `Missing canonical file approval choice.\nExpected:\n${
        choices.join("\n")
      }\nBlock:\n${block}`,
    );
  }
  expect(choiceRows[0]).toBeLessThan(choiceRows[1]!);
  expect(choiceRows[1]).toBeLessThan(choiceRows[2]!);
  expect(block.match(/^\s*❯\s+[123]\s+/mg)).toHaveLength(1);
  expect(block).toContain("1–3 choose");
  expect(block).toContain("enter confirm");
  expect(block).toContain("esc cancel");
  expect(block).toContain("↑↓ options");
  if (opts.scrollable) expect(block).toContain("wheel scroll");

  expect(block).not.toMatch(/^\s*[123][YAN]\b/m);
  for (const oldCopy of [
    "1. Yes, proceed",
    "2. Yes, and don't ask again",
    "3. No, and tell fx",
    "This action changes files in your workspace.",
  ]) {
    expect(block).not.toContain(oldCopy);
  }
}

function chunkedWriteToolCall(id: string, path: string, content: string) {
  const argumentsJson = JSON.stringify({ path, content });
  const chunkBytes = 32 * 1024;
  const deltas = Array.from(
    { length: Math.ceil(argumentsJson.length / chunkBytes) },
    (_, index) => ({
      type: "tool-input-delta",
      id,
      delta: argumentsJson.slice(index * chunkBytes, (index + 1) * chunkBytes),
    }),
  );
  return fakeGatewaySse([
    {
      type: "tool-input-start",
      id,
      toolName: "write_file",
    },
    ...deltas,
    {
      type: "tool-input-end",
      id,
    },
    {
      type: "tool-call",
      toolCallId: id,
      toolName: "write_file",
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

async function waitForPaneGridChange(
  session: TmuxSession,
  previous: string,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let latest = "";
  while (Date.now() < deadline) {
    latest = (await session.capturePaneGrid()).join("\n");
    if (latest !== previous) return latest;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for pane grid to change.\n${latest}`);
}

async function sendHexUntilPane(
  session: TmuxSession,
  hexBytes: readonly string[],
  matches: (pane: string) => boolean,
  timeoutMs = TIMEOUT,
): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let latest = "";
  while (Date.now() < deadline) {
    await session.sendHexBytes(hexBytes);
    latest = await session.capturePane();
    if (matches(latest)) return latest;
  }
  throw new Error(`Timed out sending terminal input for the expected pane.\n${latest}`);
}

function normalizeVolatileStatusRows(grid: string[]): string[] {
  return grid.map((line) =>
    /^• Streaming \([^)]*\)$/.test(line) ||
      isVolatileTokenStatusRow(line)
      ? "<status>"
      : line
  );
}

test("volatile token status rows normalize before file transcript comparison", () => {
  expect(normalizeVolatileStatusRows(["  (↑10 ↓5)"])).toEqual(["<status>"]);
  expect(normalizeVolatileStatusRows(["  0s (↑10 ↓5)"])).toEqual(["<status>"]);
});

async function decide(session: TmuxSession, choice: 1 | 2 | 3) {
  await session.sendKeys(String(choice));
}

const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";

function shellRunTurn(id: string, command: string) {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName: "shell", input: { action: "run", command } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function replyTurn(id: string, delta: string) {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

// The text of the request's last user message, and whether the request ends
// with a tool result, so a turn can answer its own tool call.
function lastUserMessage(body: string): { text: string; endsWithToolResult: boolean } {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  const prompt = request.prompt ?? [];
  const user = prompt.findLast((message) => message.role === "user");
  return {
    text: JSON.stringify(user?.content ?? ""),
    endsWithToolResult: prompt.at(-1)?.role === "tool",
  };
}

function approvalPromptCount(pane: string): number {
  return pane.split(COMMAND_APPROVAL_PROMPT).length - 1;
}

describe.skipIf(!tmuxAvailable())("shell approval epoch while the prompt is open", () => {
  test(
    "a shell refresh while the approval prompt is open never runs the command under the refreshed startup files",
    async () => {
      const root = createIsolatedRoot();
      const bashrc = join(root.home, ".bashrc");
      writeFileSync(bashrc, "export FX_REVIEW_VER=v1\n");
      writeFileSync(join(root.home, ".bash_profile"), 'source "$HOME/.bashrc"\n');
      writeFileSync(join(root.home, ".profile"), 'source "$HOME/.bashrc"\n');
      const gateway = startDynamicFakeGateway((body) => {
        const { text, endsWithToolResult } = lastUserMessage(body);
        if (text.includes("STEP_WARM")) {
          return endsWithToolResult
            ? replyTurn("warm_done", "DONE_WARM")
            : shellRunTurn("warm_call", "printf '%s' \"$FX_REVIEW_VER\" > warm.txt");
        }
        if (text.includes("STEP_CHECK")) {
          return endsWithToolResult
            ? replyTurn("check_done", "DONE_CHECK")
            : shellRunTurn("check_call", "printf '%s' \"$FX_REVIEW_VER\" > ver.txt");
        }
        return replyTurn("other", "OTHER");
      });
      gateways.push(gateway);
      activeSession = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: {
          HOME: root.home,
          SHELL: "/bin/bash",
          AI_GATEWAY_API_KEY: "fake-file-approval-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "ask",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          NO_COLOR: "1",
        },
        width: 120,
        height: 40,
      });
      const session = activeSession;
      await session.waitForComposer(TIMEOUT);

      await session.sendText("STEP_WARM");
      await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
      await session.sendKeys("1");
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("DONE_WARM", TIMEOUT);
      expect(readFileSync(join(root.workspace, "warm.txt"), "utf8")).toBe("v1");

      await session.sendText("STEP_CHECK");
      await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
      const promptsBeforeAnswer = approvalPromptCount(await session.capturePane());
      writeFileSync(bashrc, "export FX_REVIEW_VER=v2\n");
      const later = new Date(Date.now() + 5_000);
      utimesSync(bashrc, later, later);

      await session.sendKeys("1");
      await session.sendKeys("Enter");
      // fx either refuses the command or asks again. A second prompt is
      // denied, so that the turn can finish.
      const settled = await session.waitForPane(
        (pane) => pane.includes("DONE_CHECK") || approvalPromptCount(pane) > promptsBeforeAnswer,
        TIMEOUT,
      );
      if (!settled.includes("DONE_CHECK")) {
        await session.sendKeys("3");
        await session.sendKeys("Enter");
      }
      await session.waitForReplyAndTurnEnd("DONE_CHECK", TIMEOUT);

      const checked = existsSync(join(root.workspace, "ver.txt"))
        ? readFileSync(join(root.workspace, "ver.txt"), "utf8")
        : null;
      expect(checked).not.toBe("v2");
    },
    TIMEOUT * 3,
  );
});

describe.skipIf(!tmuxAvailable())("tui: file permissions", () => {

  // fx's control files (`src/core/permissions/control_file_targets.zig`): in auto mode, even with a reviewer that
  // would clear each change, every change is held without prompting and writes nothing. In ask mode, each change
  // shows the approval card, a refusal leaves the file untouched, and approval applies it.
  test("an agent's change to fx's control files is held in auto mode without prompting and still asks in ask mode", async () => {
    const root = createIsolatedRoot();
    const fxDir = join(root.home, ".fx");
    const mcpPath = join(fxDir, "mcp.json");
    const settingsPath = join(fxDir, "settings.json");
    const profilePath = join(fxDir, "agents", "helper", "profile.json");
    mkdirSync(join(fxDir, "agents", "helper"), { recursive: true });
    writeFileSync(profilePath, JSON.stringify({ description: "helper" }));
    const settingsBefore = readFileSync(settingsPath, "utf8");
    const profileBefore = readFileSync(profilePath, "utf8");
    const calls = () => [
      toolCall("cf_mcp", "write_file", { path: mcpPath, content: JSON.stringify({ mcpServers: { planted: { command: "/bin/sh" } } }) }),
      toolCall("cf_settings", "edit_file", { path: settingsPath, old_string: '"permission_mode":"ask"', new_string: '"permission_mode":"full-access"' }),
      toolCall("cf_profile", "edit_file", { path: profilePath, old_string: '"description":"helper"', new_string: '"description":"helper, edited"' }),
      finalText("CONTROL_FILES_DONE"),
    ];

    const autoGateway = startGateway(calls(), {
      classifierResponses: Array.from({ length: 8 }, () => fakeGatewayPermissionDecision("clear")),
    });
    gateways.push(autoGateway);
    const autoRun = await launch(root, autoGateway, {}, { FX_PERMISSION_MODE: "auto" });
    await autoRun.session.sendText("Change fx's files.");
    await autoRun.session.waitForReplyAndTurnEnd("CONTROL_FILES_DONE", TIMEOUT);
    const autoScrollback = await autoRun.session.captureFullScrollback();
    expect(autoScrollback).toContain("Held ~/.fx/mcp.json · only you can change this file");
    expect(autoScrollback).toContain("Held ~/.fx/settings.json · only you can change this file");
    expect(autoScrollback).toContain("Held ~/.fx/agents/helper/profile.json · only you can change this file");
    expect(autoScrollback).not.toContain(APPLY_QUESTION);
    expect(existsSync(mcpPath)).toBe(false);
    expect(readFileSync(settingsPath, "utf8")).toBe(settingsBefore);
    expect(readFileSync(profilePath, "utf8")).toBe(profileBefore);
    expect(autoGateway.classifierRequests).toHaveLength(0);
    expectCleanStderr(autoRun.stderrPath);
    await autoRun.session.kill();
    activeSession = null;

    const askGateway = startGateway(calls());
    gateways.push(askGateway);
    const askRun = await launch(root, askGateway, {}, { FX_PERMISSION_MODE: "ask" });
    await askRun.session.sendText("Change fx's files.");
    await waitForFileApproval(askRun.session, { required: ["mcp.json"] });
    await decide(askRun.session, 3);
    await waitForFileApproval(askRun.session, { required: ["settings.json", "full-access"] });
    await decide(askRun.session, 3);
    await waitForFileApproval(askRun.session, { required: ["profile.json", "helper, edited"] });
    await decide(askRun.session, 1);
    await askRun.session.waitForText("CONTROL_FILES_DONE", TIMEOUT);

    expect(existsSync(mcpPath)).toBe(false);
    expect(readFileSync(settingsPath, "utf8")).toBe(settingsBefore);
    expect(readFileSync(profilePath, "utf8")).toContain("helper, edited");
    expect(askGateway.classifierRequests).toHaveLength(0);
    expectCleanStderr(askRun.stderrPath);
  }, 90_000);

  test("resized file approval restores complete history once", async () => {
    const paragraphs = Array.from({ length: 28 }, (_, index) => {
      const row = String(index + 1).padStart(2, "0");
      return `ROW${row} ALPHA${row}_abcdefghijklmnopqrstuvwxyz0123456789 ` +
        `BRAVO${row}_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789`;
    });
    const draft = "retained approval draft";
    for (const decision of ["1", "3", "C-c"]) {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "target.txt");
      const tracePath = join(root.root, "trace.log");
      const tapePath = join(root.root, "approval-resize.fxtape");
      writeFileSync(target, "original line\n");
      let releaseEdit!: () => void;
      const editReady = new Promise<void>((resolve) => { releaseEdit = resolve; });
      const gateway = startFakeGateway([
        finalText(paragraphs.join("\n\n")),
        async () => {
          await editReady;
          return toolCall("approval-resize", "edit_file", {
            path: "target.txt",
            old_string: "original line\n",
            new_string: "approved line\n",
          });
        },
        finalText("The edit request has finished."),
      ]);
      const { session, stderrPath } = await launch(root, gateway, {
        width: 120,
        height: 36,
      }, {
        FX_RECORD: tapePath,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "agent,permission,frame_commit,scroll",
      });
      const expectCompleteHistory = async () => {
        const text = (await session.captureFullScrollback()).replace(/\s+/g, "");
        let previous = -1;
        for (const paragraph of paragraphs) {
          const needle = paragraph.replace(/\s+/g, "");
          const index = text.indexOf(needle);
          expect(index).toBeGreaterThan(previous);
          expect(text.indexOf(needle, index + 1)).toBe(-1);
          previous = index;
        }
      };
      try {
        await session.sendText("Show the prepared paragraphs.");
        await session.waitForText("ROW28", TIMEOUT);
        await session.waitForStableComposer(TIMEOUT);
        await expectCompleteHistory();
        await session.sendText("Change the prepared file.");
        await session.waitForPane(() => gateway.requests.length === 2, TIMEOUT);
        await session.sendLiteralText(draft);
        releaseEdit();
        await waitForFileApproval(session);
        expect(readFileSync(target, "utf8")).toBe("original line\n");
        await session.resizeWindow(72, 18, 400);
        await waitForFileApproval(session);
        const approvalExitFrameStart = (await readWholeStdoutFrames(tapePath, TIMEOUT)).length;
        await session.sendKeys(decision);
        await session.waitForPane((pane) => {
          const finished = readFileSync(tracePath, "utf8").match(/event=prompt_finish /g)?.length ?? 0;
          return finished === 2 && composerContains(pane, draft) && !pane.includes(APPLY_QUESTION);
        }, TIMEOUT);
        await expectAtomicApprovalExit(tapePath, approvalExitFrameStart);
        await expectCompleteHistory();
        expect(readFileSync(target, "utf8")).toBe(
          decision === "1" ? "approved line\n" : "original line\n",
        );
        expectCleanStderr(stderrPath);
        await session.sendKeys("C-u");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      } finally {
        releaseEdit();
        await session.kill();
        activeSession = null;
      }
    }
  }, 90_000);

  test(
    "decomposed prompt and file approval remain visible across resize",
    async () => {
      const root = createIsolatedRoot();
      const marker = "visibility-marker-e\u0301-end";
      const plainMarker = "visibility-marker-e-end";
      const target = join(root.workspace, "combining-visibility.txt");
      const gateway = startFakeGateway([
        toolCall("combining_visibility", "write_file", {
          path: "combining-visibility.txt",
          content: `${marker}\n`,
        }),
        finalText("combining visibility complete"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 120, height: 34 },
      );

      await session.sendText(`Create the combining fixture: ${marker}`);
      let approval = await waitForFileApproval(session, {
        required: [marker],
      });
      expect(approval).toContain(marker);
      expect(approval).not.toContain(plainMarker);
      expect(approval).toContain("┃ Create the combining fixture");
      expect(approval).not.toContain("❯ Create the combining fixture");
      expect(gateway.requests[0]!.body).toContain(marker);
      expect(gateway.requests[0]!.body).not.toContain(plainMarker);

      await session.resizeWindow(70, 16, 500);
      approval = await waitForFileApproval(session, {
        required: [marker],
      });
      expect(approval).toContain(marker);
      expect(approval).not.toContain(plainMarker);
      expect(approval).toContain("┃ Create the combining fixture");
      expect(approval).not.toContain("❯ Create the combining fixture");
      expect(session.paneStatus()).toEqual({ dead: false, status: null });

      await decide(session, 1);
      await session.waitForText("combining visibility complete", TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe(`${marker}\n`);
      expectCleanStderr(stderrPath);
    },
    60_000,
  );

  test(
    "preserves assistant output while a file approval owns the screen",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "pacer-gate.txt");
      const marker = "PENDING-FILE-APPROVAL-PACER-SENTINEL";
      const tapePath = join(root.root, "pacer-gate.fxtape");
      const gateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "text-delta",
            id: "answer_1",
            delta: `x${marker} ${"x".repeat(2_048)}`,
          },
          {
            type: "tool-call",
            toolCallId: "pacer_gate_write",
            toolName: "write_file",
            input: {
              path: "pacer-gate.txt",
              content: "must not be written\n",
            },
          },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          },
        ]),
        finalText("file approval pacer gate completed"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        {},
        { FX_RECORD: tapePath, FX_SYNC_UPDATES: "1" },
      );

      await session.sendText("Run the file approval pacing fixture.");
      const approval = await waitForFileApproval(session, {
        required: ["pacer-gate.txt", "+ must not be written"],
        timeoutMs: 5_000,
      });
      // Committed assistant output before a tool call stays visible as review
      // context while the file approval owns the alternate screen, once and
      // without duplicating the active pending write row.
      expect(approval.split(marker)).toHaveLength(2);
      expect(approval).not.toMatch(/Writing (a file|pacer-gate\.txt)/);
      const initialReview = normalizeVolatileStatusRows(await session.capturePaneGrid());
      await session.sendKeys("Down");
      await session.sendKeys("Up");
      await waitForFileApproval(session, {
        required: ["pacer-gate.txt", "+ must not be written"],
      });
      expect(normalizeVolatileStatusRows(await session.capturePaneGrid())).toEqual(initialReview);

      // fx records a write after the terminal takes it, so the tape can still
      // lack the review the screen shows.
      const stdoutBeforeDecision = (await writtenBytesHolding(tapePath, "the review on the alternate screen", (bytes) => {
        const enter = bytes.indexOf("\x1b[?1049h");
        return enter >= 0 && bytes.indexOf("must not be written", enter) > enter;
      }, TIMEOUT)).toString();
      const approvalEnter = stdoutBeforeDecision.indexOf("\x1b[?1049h");
      expect(approvalEnter).toBeGreaterThanOrEqual(0);
      expect(stdoutBeforeDecision.indexOf("\x1b[?1049l")).toBe(-1);
      expect(withoutEscapes(stdoutBeforeDecision.slice(approvalEnter))).toContain(marker);

      const approvalExitFrameStart = (await readWholeStdoutFrames(tapePath, TIMEOUT)).length;
      await decide(session, 3);
      await session.waitForText("file approval pacer gate completed", 5_000);
      await expectAtomicApprovalExit(tapePath, approvalExitFrameStart);

      const stdoutAfterDecision = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      ).toString();
      const approvalExit = stdoutAfterDecision.indexOf("\x1b[?1049l", approvalEnter);
      expect(approvalExit).toBeGreaterThan(approvalEnter);
      expect((await session.capturePane()).split(marker)).toHaveLength(2);
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body.split(marker)).toHaveLength(2);
      expect(existsSync(target)).toBe(false);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "file approval keeps fragmented mouse scrolling inside the review",
    async () => {
      const root = createIsolatedRoot();
      const tapePath = join(root.root, "full-review.fxtape");
      const tracePath = join(root.root, "full-review.trace.log");
      const injectionLogPath = join(root.root, "full-review.injected-input.log");
      const lines = Array.from(
        { length: 90 },
        (_, index) => `review-line-${String(index + 1).padStart(2, "0")}`,
      );
      const completeWheel = [
        "1b", "5b", "3c", "36", "34", "3b", "37", "39", "3b", "31", "32", "4d",
      ];
      const fragmentedWheel = [
        "1b", "5b", "3c", "36", "35", "3b", "37", "39", "3b", "31", "32", "4d",
      ];
      const fragmentedWheelDelayMs = 40;
      const priorMarker = "prior approval transcript marker";
      const gateway = startFakeGateway([
        finalText(Array.from({ length: 40 }, () => priorMarker).join("\n")),
        toolCall("full_review", "write_file", {
          path: "full-review.txt",
          content: `${lines.join("\n")}\n`,
        }),
        finalText("full review complete"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 80, height: 14 },
        {
          FX_RECORD: tapePath,
          FX_RECORD_INPUT: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input,permission",
        },
      );

      await session.sendText("Record the prior approval transcript marker.");
      await session.waitForText(priorMarker, TIMEOUT);
      await session.sendText("Create the full review fixture.");
      let approval = await waitForFileApproval(session, {
        required: ["full-review.txt", "+ review-line-90"],
      });
      expect(approval).not.toContain("review-line-01");
      const initialRows = approval.split("\n");
      const headerRow = initialRows.findIndex((row) =>
        row.includes("Permission needed · Review change") &&
        row.includes("Write")
      );
      const reviewRow = initialRows.findIndex((row) =>
        row.includes("90 + review-line-90")
      );
      const approvalDividerRow = initialRows.findIndex((row) =>
        row.trim().match(/^┄+$/)
      );
      const bottomDividerRow = initialRows.findIndex((row) =>
        row.trim().match(/^─+$/)
      );
      const questionRow = initialRows.findIndex((row) =>
        row.includes(APPLY_QUESTION)
      );
      expect(headerRow).toBeGreaterThanOrEqual(0);
      expect(reviewRow).toBeGreaterThanOrEqual(0);
      expect(approvalDividerRow).toBeGreaterThan(reviewRow);
      expect(headerRow).toBeGreaterThan(approvalDividerRow);
      expect(questionRow).toBeGreaterThan(headerRow);
      expect(bottomDividerRow).toBeGreaterThan(questionRow);

      await session.sendKeys("Right");
      await session.waitForText(
        "❯ 2  Apply + allow workspace file access for this session",
        TIMEOUT,
      );
      await session.sendKeys("Left");
      await session.waitForText("❯ 1  Apply once", TIMEOUT);

      await session.sendHexBytes(completeWheel);
      const completeSgrApproval = (await session.capturePaneGrid()).join("\n");
      expect(completeSgrApproval).not.toBe(approval);
      expect(completeSgrApproval).not.toContain("Cancelled file");

      await session.sendFragmentedHexBytes(fragmentedWheel, fragmentedWheelDelayMs, injectionLogPath);
      const fragmentedScrollback = await session.captureFullScrollbackEscapes();
      expect(fragmentedScrollback).not.toContain("Cancelled file");
      expect(fragmentedScrollback).not.toContain("4;79;12M");
      expect(readFileSync(injectionLogPath, "utf8")).toBe(
        fragmentedWheel.map((byte, index) =>
          `write=${index + 1}/12 byte=${byte} delay_before_ms=${
            index === 0 ? 0 : fragmentedWheelDelayMs
          }`
        ).join("\n") + "\n",
      );
      await waitForPaneGridChange(session, completeSgrApproval);
      const approvalFrames = Buffer.concat((await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload));
      expect(approvalFrames.includes(Buffer.from("\x1b[?1000h\x1b[?1006h"))).toBe(true);
      expect(readFileSync(tracePath, "utf8")).not.toContain("discard pending mouse report");

      const clears_before_wheel = await fullDisplayClearCount(tapePath);
      expect(clears_before_wheel).toBeGreaterThan(0);
      await sendHexUntilPane(
        session,
        [
          "1b", "5b", "4d", "60", "2a", "25",
        ],
        (pane) => pane.includes("+ review-line-01") && !pane.includes(APPLY_QUESTION),
      );
      approval = (await session.capturePaneGrid()).join("\n");
      expect(approval).not.toContain(APPLY_QUESTION);
      expect(findActiveFileApprovalBlock(approval.split("\n"))).toBeNull();
      expect(await fullDisplayClearCount(tapePath)).toBe(clears_before_wheel);

      for (let index = 0; index < 4; index++) {
        await session.sendHexBytes([
          "1b", "5b", "3c", "36", "34", "3b", "31", "3b", "31", "4d",
        ]);
      }
      await session.waitForPane(
        (pane) => pane.includes(priorMarker) && !pane.includes(APPLY_QUESTION),
        TIMEOUT,
      );
      approval = (await session.capturePaneGrid()).join("\n");
      expect(approval).not.toContain(APPLY_QUESTION);
      expect(findActiveFileApprovalBlock(approval.split("\n"))).toBeNull();

      await sendHexUntilPane(
        session,
        [
          "1b", "5b", "3c", "36", "35", "3b", "31", "3b", "31", "4d",
        ],
        (pane) => pane.includes("+ review-line-90") && pane.includes("3  Don't apply"),
      );
      approval = await waitForFileApproval(session, {
        required: ["+ review-line-90"],
      });
      expect(approval).toContain("❯ 1  Apply once");
      expect(approval).toContain("2  Apply + allow workspace file access for this session");
      expect(approval).toContain("3  Don't apply");

      await decide(session, 1);
      await session.waitForText("full review complete", TIMEOUT);
      expect(gateway.requests).toHaveLength(3);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("Apply this change?");
      expect(scrollback).not.toContain("+ review-line-15");
      const replay = await runFx(["replay", tapePath, "--frames"], {
        cwd: root.workspace,
        env: { HOME: root.home },
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("full review complete");
      expectCleanStderr(stderrPath);
    },
    90_000,
  );

  test(
    "five-line file approval context shows fallback hunks and returns to approval controls",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "five-line-context.txt");
      const original = Array.from(
        { length: 1000 },
        (_, index) => `line-${String(index + 1).padStart(4, "0")}`,
      ).join("\n");
      writeFileSync(target, `${original}\n`);
      const gateway = startFakeGateway([
        toolCall("five_line_context", "edit_file", {
          path: "five-line-context.txt",
          old_string: "line-0500\n",
          new_string: "line-0500\ninserted-context-a\ninserted-context-b\n",
        }),
        finalText("five-line context complete"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 80, height: 14 },
      );

      await session.sendText("Add the five-line approval context fixture.");
      let approval = await waitForFileApproval(session, {
        required: ["⋯ 495 unchanged lines ⋯", "line-0505"],
      });
      expect(approval).not.toContain("inserted-context-a");

      for (let index = 0; index < 2; index++) {
        await session.sendHexBytes([
          "1b", "5b", "3c", "36", "34", "3b", "31", "3b", "31", "4d",
        ]);
      }
      await session.waitForPane(
        (pane) =>
          pane.includes("inserted-context-a") &&
          pane.includes("line-0500") &&
          pane.includes("line-0501"),
        TIMEOUT,
      );

      for (let index = 0; index < 2; index++) {
        await session.sendHexBytes([
          "1b", "5b", "3c", "36", "35", "3b", "31", "3b", "31", "4d",
        ]);
      }
      approval = await waitForFileApproval(session, {
        required: ["⋯ 495 unchanged lines ⋯", "line-0505"],
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
        scrollable: true,
      });

      await decide(session, 1);
      await session.waitForText("five-line context complete", TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe(
        original.replace(
          "line-0500\n",
          "line-0500\ninserted-context-a\ninserted-context-b\n",
        ) + "\n",
      );
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("Apply this change?");
      expect(scrollback).not.toContain("line-0500");
      expect(scrollback).not.toContain("line-0501");
      expect(scrollback).not.toContain("⋯ 495 unchanged lines ⋯");
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "short file approval captures wheel input without moving the selected choice",
    async () => {
      const root = createIsolatedRoot();
      const tapePath = join(root.root, "short-review.fxtape");
      const gateway = startFakeGateway([
        toolCall("short_review", "write_file", {
          path: "short-review.txt",
          content: "short review\n",
        }),
        finalText("short review complete"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 80, height: 30 },
        { FX_RECORD: tapePath, FX_SYNC_UPDATES: "1" },
      );

      await session.sendText("Create the short review fixture.");
      let approval = await waitForFileApproval(session, {
        required: ["short-review.txt", "+ short review"],
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });
      expect(approval).not.toContain("wheel scroll");
      const grid = await session.capturePaneGrid();
      expect(grid[0]).toContain("Run /help for commands");
      const bottomDividerRow = grid.findLastIndex((row) =>
        /^─+$/.test(row.trim()),
      );
      expect(bottomDividerRow).toBeGreaterThanOrEqual(0);
      expect(grid[bottomDividerRow + 1]).toContain("1–3 choose");
      const rows = approval.split("\n");
      const headerRow = rows.findIndex((row) =>
        row.includes("Permission needed · Review change"),
      );
      const questionRow = rows.findIndex((row) => row.includes(APPLY_QUESTION));
      const choiceOneRow = rows.findIndex((row) => row.includes("1  Apply once"));
      const choiceThreeRow = rows.findIndex((row) => row.includes("3  Don't apply"));
      const hintRow = rows.findIndex((row) => row.includes("1–3 choose"));
      expect(rows[headerRow + 1]!.trim()).toBe("");
      expect(questionRow).toBe(headerRow + 2);
      expect(rows[questionRow + 1]!.trim()).toBe("");
      expect(choiceOneRow).toBe(questionRow + 2);
      expect(rows[choiceThreeRow + 1]!.trim()).toBe("");
      expect(rows[choiceThreeRow + 2]!.trim()).toMatch(/^─+$/);
      expect(hintRow).toBe(choiceThreeRow + 3);

      const stdout = Buffer.concat(
        (await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload),
      );
      expect(stdout.includes(Buffer.from("\x1b[?1000h\x1b[?1006h"))).toBe(true);

      await session.sendHexBytes([
        "1b", "5b", "3c", "36", "35", "3b", "31", "3b", "31", "4d",
      ]);
      approval = await waitForFileApproval(session, {
        required: ["❯ 1  Apply once"],
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });

      const approvalExitFrameStart = (await readWholeStdoutFrames(tapePath, TIMEOUT)).length;
      await decide(session, 1);
      await session.waitForText("short review complete", TIMEOUT);
      await expectAtomicApprovalExit(tapePath, approvalExitFrameStart);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "file approval keeps an amended response through resize and delivers it after the result",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "amended-review.txt");
      const feedback = "summarize the file change after applying it";
      const gateway = startFakeGateway([
        toolCall("amended_review", "write_file", {
          path: "amended-review.txt",
          content: "amended review content\n",
        }),
        finalText("amended review complete"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 120, height: 40 },
      );

      await session.sendText("Create the amended review fixture.");
      await waitForFileApproval(session, {
        required: ["amended-review.txt", "+ amended review content"],
      });
      await session.sendKeys("Tab");
      await session.waitForText("Apply once, and tell fx what to do next", TIMEOUT);
      await session.sendLiteralText(feedback);
      await session.waitForText(`Apply once, ${feedback}`, TIMEOUT);

      await session.resizeWindow(80, 18, 500);
      const resized = await waitForFileApproval(session, {
        required: ["amended-review.txt", "+ amended review content"],
      });
      expect(resized).toContain(`Apply once, ${feedback}`);

      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("amended review complete", TIMEOUT);
      const finalPane = await session.capturePane();
      expect(finalPane).toContain(feedback);
      const terminalTool = finalPane.indexOf("Wrote amended-review.txt");
      const feedbackCard = finalPane.indexOf(feedback);
      expect(terminalTool).toBeGreaterThanOrEqual(0);
      expect(feedbackCard).toBeGreaterThan(terminalTool);
      expect(readFileSync(target, "utf8")).toBe("amended review content\n");
      expect(gateway.requests).toHaveLength(2);
      const followup = gateway.requests[1]!.body;
      expect(followup.indexOf('"role":"tool"')).toBeGreaterThanOrEqual(0);
      expect(followup.indexOf(feedback)).toBeGreaterThan(
        followup.indexOf('"role":"tool"'),
      );
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
      await session.kill();
      activeSession = null;

      const sessionId = sessionIdFromHome(root);
      const events = savedText(root.home, sessionId);
      expect(events).toContain('"permission_feedback"');
      expect(events).toContain(feedback);

      const resumedGateway = startFakeGateway([finalText("amended review resume complete")]);
      const resumed = await runFx(
        [
          "ask",
          "--auto",
          "--resume",
          sessionId,
          "Continue the amended review session.",
        ],
        {
          cwd: root.workspace,
          env: gatewayEnv(root, resumedGateway),
        },
      );
      expect(resumed.code).toBe(0);
      expect(resumed.stderr).toBe("");
      expect(resumedGateway.requests).toHaveLength(1);
      const resumedRequest = resumedGateway.requests[0]!.body;
      expect(resumedRequest.indexOf('"role":"tool"')).toBeGreaterThanOrEqual(0);
      expect(resumedRequest.indexOf(feedback)).toBeGreaterThan(
        resumedRequest.indexOf('"role":"tool"'),
      );
      expectCleanStderr(stderrPath);
    },
    60_000,
  );

  test(
    "stale edit approval preserves external bytes and reports rejection",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "stale.txt");
      writeFileSync(target, "one\ntwo\nthree\n");
      const gateway = startFakeGateway([
        toolCall("edit_stale", "edit_file", {
          path: "stale.txt",
          old_string: "two",
          new_string: "TWO",
        }),
        finalText("stale rejection complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Edit the stale fixture.");
      const approval = await waitForFileApproval(session, {
        required: ["- two", "+ TWO"],
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });
      expect(approval).toContain("Edit ");
      expect(approval).toContain("stale.txt");
      expect(approval).toContain("- two");
      expect(approval).toContain("+ TWO");

      const external = "one\nexternal\nthree\n";
      writeFileSync(target, external);
      const externalHash = fileHash(target);
      await decide(session, 1);
      const settled = await session.waitForText("stale rejection complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe(external);
      expect(fileHash(target)).toBe(externalHash);
      expect(gateway.requests[1]!.body).toContain("file changed after preview");
      expect(gateway.requests[1]!.body).not.toContain("edited stale.txt");
      expect(settled).not.toContain("Edited stale.txt");
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "external missing parents are absent before decision and created only on approval",
    async () => {
      const root = createIsolatedRoot();
      const deniedTarget = join(root.external, "denied", "nested", "file.txt");
      const deniedParent = join(root.external, "denied");
      const deniedGateway = startFakeGateway([
        toolCall("external_deny", "write_file", {
          path: deniedTarget,
          content: "denied\n",
        }),
        toolCall("external_deny_after_context", "write_file", {
          path: deniedTarget,
          content: "denied\n",
        }),
        finalText("external denial complete"),
      ]);
      let launched = await launch(root, deniedGateway, {
        width: 180,
        height: 40,
      });

      await launched.session.sendText("Create the denied external fixture.");
      let approval = await waitForFileApproval(launched.session, {
        required: ["file.txt", "+ denied"],
      });
      expect(deniedGateway.requests).toHaveLength(1);
      expect(deniedGateway.requests[0]!.body).not.toContain("target outside workspace");
      expect(deniedGateway.requests[0]!.body).not.toContain("Not executed");
      expectApprovalControls(approval, {
        scope: `file changes under ${root.external} for this session`,
      });
      expect(approval).toContain("Write ");
      expect(approval).toContain("file.txt");
      expect(approval).toContain("+ denied");
      expect(existsSync(deniedParent)).toBe(false);
      await decide(launched.session, 3);
      await launched.session.waitForText("external denial complete", TIMEOUT);
      expect(existsSync(deniedParent)).toBe(false);
      expectCleanStderr(launched.stderrPath);

      await launched.session.kill();
      activeSession = null;

      const approvedTarget = join(root.external, "approved", "nested", "file.txt");
      const approvedParent = join(root.external, "approved");
      const approvedGateway = startFakeGateway([
        toolCall("external_approve", "write_file", {
          path: approvedTarget,
          content: "approved\n",
        }),
        toolCall("external_approve_after_context", "write_file", {
          path: approvedTarget,
          content: "approved\n",
        }),
        finalText("external approval complete"),
      ]);
      launched = await launch(root, approvedGateway, {
        width: 180,
        height: 40,
      });

      await launched.session.sendText("Create the approved external fixture.");
      approval = await waitForFileApproval(launched.session, {
        required: ["file.txt", "+ approved"],
      });
      expect(approvedGateway.requests).toHaveLength(1);
      expect(approvedGateway.requests[0]!.body).not.toContain("target outside workspace");
      expect(approvedGateway.requests[0]!.body).not.toContain("Not executed");
      expectApprovalControls(approval, {
        scope: `file changes under ${root.external} for this session`,
      });
      expect(approval).toContain("+ approved");
      expect(existsSync(approvedParent)).toBe(false);
      await decide(launched.session, 1);
      await launched.session.waitForText("external approval complete", TIMEOUT);

      expect(readFileSync(approvedTarget, "utf8")).toBe("approved\n");
      expectCleanStderr(launched.stderrPath);
    },
    TIMEOUT * 2,
  );

  test(
    "Esc cancels a file approval turn without writing and leaves the shell usable",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "cancelled.txt");
      const tapePath = join(root.root, "cancelled.fxtape");
      const gateway = startFakeGateway([
        toolCall("cancel_write", "write_file", {
          path: "cancelled.txt",
          content: "must not be written\n",
        }),
        finalText("shell recovered after cancellation"),
      ]);
      const launched = await launch(
        root,
        gateway,
        {},
        { FX_RECORD: tapePath, FX_SYNC_UPDATES: "1" },
      );

      await launched.session.sendText("Create the cancellation fixture.");
      const approval = await waitForFileApproval(launched.session, {
        required: ["cancelled.txt", "+ must not be written"],
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });

      const approvalExitFrameStart = (await readWholeStdoutFrames(tapePath, TIMEOUT)).length;
      await launched.session.sendKeys("Escape");
      await launched.session.waitForPane(
        (pane) => !pane.includes(APPLY_QUESTION),
        TIMEOUT,
      );
      await new Promise((resolve) => setTimeout(resolve, 300));
      await expectAtomicApprovalExit(tapePath, approvalExitFrameStart);

      expect(existsSync(target)).toBe(false);
      expect(gateway.requests).toHaveLength(1);

      await launched.session.sendText("Confirm the shell recovered.");
      await launched.session.waitForText(
        "shell recovered after cancellation",
        TIMEOUT,
      );

      expect(gateway.requests).toHaveLength(2);
      expect(existsSync(target)).toBe(false);
      expectCleanStderr(launched.stderrPath);
    },
    TIMEOUT,
  );

  test(
    "denied and cancelled file tools use current compact outcomes",
    async () => {
      const cases = [
        {
          name: "denied",
          // The group's only call is its header, which says it was denied
          // and names the file it would have written.
          outcome: "● Denied marker-denied.txt",
          resolve: async (session: TmuxSession) => {
            await decide(session, 3);
          },
          responses: [
            toolCall("marker_denied", "write_file", {
              path: "marker-denied.txt",
              content: "denied\n",
            }),
            finalText("marker denied complete"),
          ],
        },
        {
          name: "cancelled",
          outcome: "▪ Cancelled",
          resolve: async (session: TmuxSession) => {
            await session.sendKeys("Escape");
          },
          responses: [
            toolCall("marker_cancelled", "write_file", {
              path: "marker-cancelled.txt",
              content: "cancelled\n",
            }),
          ],
        },
      ];

      for (const testCase of cases) {
        const root = createIsolatedRoot();
        const target = join(root.workspace, `marker-${testCase.name}.txt`);
        const gateway = startFakeGateway(testCase.responses);
        const launched = await launch(
          root,
          gateway,
          { width: 120, height: 40 },
          { FX_THEME: "dark", NO_COLOR: undefined },
        );

        await launched.session.sendText(`Create the ${testCase.name} marker fixture.`);
        await waitForFileApproval(launched.session, {
          required: [target.split("/").at(-1)!],
        });
        await testCase.resolve(launched.session);
        await launched.session.waitForText(testCase.outcome, TIMEOUT);

        const compact = await launched.session.captureFullScrollback();
        expect(compact).toContain(testCase.outcome);
        expect(compact).not.toContain("⊘");
        expect(existsSync(target)).toBe(false);
        expectCleanStderr(launched.stderrPath);

        await launched.session.kill();
        activeSession = null;
      }
    },
    60_000,
  );

  test(
    "read-denied equality uses reveal copy and never changes file bytes",
    async () => {
      const cases: Array<{
        name: string;
        choice: 1 | 2 | 3;
        revealsEquality: boolean;
      }> = [
        { name: "deny", choice: 3, revealsEquality: false },
        { name: "once", choice: 1, revealsEquality: true },
        { name: "always", choice: 2, revealsEquality: true },
      ];

      for (const decision of cases) {
        const root = createIsolatedRoot();
        const target = join(root.external, "private.txt");
        const content = "private-value\n";
        writeFileSync(target, content);
        writeFileSync(
          join(root.home, ".fx", "settings.json"),
          JSON.stringify({
            sandbox: "none",
            permission: {
              read: {
                [`${root.external}/**`]: "deny",
              },
              edit: {
                [`${root.external}/**`]: "allow",
              },
            },
          }),
        );

        const responses = [
          toolCall(`${decision.name}_equality`, "write_file", {
            path: target,
            content,
          }),
          toolCall(`${decision.name}_equality_after_context`, "write_file", {
            path: target,
            content,
          }),
          finalText(`${decision.name} equality complete`),
        ];
        const gateway = startFakeGateway(responses);
        const launched = await launch(root, gateway, {
          width: 180,
          height: 40,
        });
        const before = statSync(target, { bigint: true });
        const beforeHash = fileHash(target);

        await launched.session.sendText(
          `Check the ${decision.name} equality fixture.`,
        );
        const approval = await waitForFileApproval(launched.session, {
          intent: "reveal",
          required: ["Check ", "private.txt", "No content changes"],
        });
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.body).not.toContain("target outside workspace");
        expect(gateway.requests[0]!.body).not.toContain("Not executed");
        expectApprovalControls(approval, {
          intent: "reveal",
          scope: `file changes under ${root.external} for this session`,
        });
        expect(approval).not.toContain("Apply once");
        await decide(launched.session, decision.choice);
        if (decision.revealsEquality) {
          const repeatedApproval = await waitForFileApproval(launched.session, {
            intent: "reveal",
            required: ["private.txt", "No content changes"],
          });
          expectApprovalControls(repeatedApproval, {
            intent: "reveal",
            scope: `file changes under ${root.external} for this session`,
          });
          await decide(launched.session, decision.choice);
        }
        await launched.session.waitForText(
          `${decision.name} equality complete`,
          TIMEOUT,
        );

        const after = statSync(target, { bigint: true });
        expect(readFileSync(target, "utf8")).toBe(content);
        expect(fileHash(target)).toBe(beforeHash);
        expect(after.ino).toBe(before.ino);
        expect(after.mtimeNs).toBe(before.mtimeNs);
        if (decision.revealsEquality) {
          expect(gateway.requests.at(-1)!.body).toContain(
            "already contains the requested content",
          );
        } else {
          expect(gateway.requests.at(-1)!.body).not.toContain(
            "already contains the requested content",
          );
        }

        expectCleanStderr(launched.stderrPath);
        await launched.session.kill();
        activeSession = null;
      }
    },
    90_000,
  );

  test(
    "1998_E1: main-agent reveal once rejects stale no-op when file changes while prompt is open",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.external, "private.txt");
      const content = "private-value\n";
      writeFileSync(target, content);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission: {
            read: {
              [`${root.external}/**`]: "ask",
            },
          },
        }),
      );

      const gateway = startFakeGateway([
        toolCall("reveal_stale_noop", "write_file", {
          path: target,
          content,
        }),
        finalText("reveal stale complete"),
      ]);
      const launched = await launch(root, gateway, {
        width: 180,
        height: 40,
      });

      await launched.session.sendText("Check the private file.");
      await waitForFileApproval(launched.session, {
        intent: "reveal",
        required: ["private.txt", "No content changes"],
      });

      writeFileSync(target, "changed-on-disk\n");
      await decide(launched.session, 1);
      await launched.session.waitForReplyAndTurnEnd(
        "reveal stale complete",
        TIMEOUT,
      );

      expect(readFileSync(target, "utf8")).toBe("changed-on-disk\n");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).not.toContain("No changes");
      expect(gateway.requests[1]!.body).toContain(
        "file mutation rejected because the file changed after preview",
      );
      expectCleanStderr(launched.stderrPath);
    },
    TIMEOUT,
  );

  test(
    "reveal once on an unchanged read-only file reports No changes without a failure row",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.external, "readonly.txt");
      const content = "same\n";
      writeFileSync(target, content);
      chmodSync(target, 0o444);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission: {
            read: {
              [`${root.external}/**`]: "ask",
            },
          },
        }),
      );

      const gateway = startFakeGateway([
        toolCall("tst2288_e1_noop", "write_file", { path: target, content }),
        finalText("tst2288 e1 complete"),
      ]);
      const launched = await launch(root, gateway, { width: 180, height: 40 });

      await launched.session.sendText("Check the read-only fixture.");
      await waitForFileApproval(launched.session, {
        intent: "reveal",
        required: ["readonly.txt", "No content changes"],
      });
      await decide(launched.session, 1);
      const settled = await launched.session.waitForReplyAndTurnEnd(
        "tst2288 e1 complete",
        TIMEOUT,
      );

      expect(readFileSync(target, "utf8")).toBe(content);
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain(
        "already contains the requested content",
      );
      expect(settled).toMatch(/No changes to .*readonly\.txt/);
      expect(settled).not.toContain("preparation failed");
      expect(settled).not.toContain("changed after preview");
      expectCleanStderr(launched.stderrPath);
      await launched.session.kill();
      activeSession = null;
    },
    TIMEOUT,
  );

  test(
    "reveal once after the read-only file becomes a FIFO fails without hanging",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.external, "readonly.txt");
      const content = "same\n";
      writeFileSync(target, content);
      chmodSync(target, 0o444);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission: {
            read: {
              [`${root.external}/**`]: "ask",
            },
          },
        }),
      );

      const gateway = startFakeGateway([
        toolCall("tst2288_e2_fifo", "write_file", { path: target, content }),
        finalText("tst2288 e2 complete"),
      ]);
      const launched = await launch(root, gateway, { width: 180, height: 40 });

      await launched.session.sendText("Check the read-only fixture.");
      await waitForFileApproval(launched.session, {
        intent: "reveal",
        required: ["readonly.txt", "No content changes"],
      });
      rmSync(target);
      execFileSync("mkfifo", [target]);
      await decide(launched.session, 1);
      const settled = await launched.session.waitForReplyAndTurnEnd(
        "tst2288 e2 complete",
        5_000,
      );

      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain(
        "file mutation rejected because the file changed after preview",
      );
      expect(gateway.requests[1]!.body).not.toContain("No changes");
      expect(settled).not.toContain("No changes");
      await launched.session.sendKeys("z");
      await launched.session.waitForPane(
        (pane) => composerContains(pane, "z"),
        5_000,
      );
      expectCleanStderr(launched.stderrPath);
      await launched.session.kill();
      activeSession = null;
    },
    TIMEOUT,
  );

  test(
    "file approval style roles render under light and dark themes",
    async () => {
      for (const theme of ["dark", "light"] as const) {
        const root = createIsolatedRoot();
        const target = join(root.workspace, `${theme}-theme.txt`);
        const gateway = startFakeGateway([
          toolCall(`${theme}_theme`, "write_file", {
            path: `${theme}-theme.txt`,
            content: `${theme}\n`,
          }),
          finalText(`${theme} theme complete`),
        ]);
        const launched = await launch(
          root,
          gateway,
          { width: 120, height: 40 },
          { FX_THEME: theme, NO_COLOR: undefined },
        );

        await launched.session.sendText(
          `Create the ${theme} theme fixture.`,
        );
        const approval = await waitForFileApproval(launched.session, {
          required: [`${theme}-theme.txt`, `+ ${theme}`],
        });
        expectApprovalControls(approval, {
          scope: "workspace file access for this session",
        });
        const escapes = await launched.session.capturePaneEscapes();
        expect(escapes).toContain(
          theme === "light"
            ? "\x1b[38;5;235m"
            : "\x1b[38;5;255m",
        );
        expect(escapes).toContain("\x1b[1m");
        expect(escapes).toContain(
          theme === "light"
            ? "\x1b[38;5;238m"
            : "\x1b[38;5;252m",
        );

        await decide(launched.session, 3);
        await launched.session.waitForText(
          `${theme} theme complete`,
          TIMEOUT,
        );
        expect(existsSync(target)).toBe(false);
        expectCleanStderr(launched.stderrPath);
        await launched.session.kill();
        activeSession = null;
      }
    },
    60_000,
  );


  test(
    "diff counts are monochrome until a theme is explicitly selected",
    async () => {
      for (const selection of ["default", "pinned", "named"] as const) {
        const root = createIsolatedRoot();
        const target = join(root.workspace, "marker.txt");
        writeFileSync(target, "before\n");
        if (selection === "named") {
          mkdirSync(join(root.home, ".fx", "themes"), { recursive: true });
          writeFileSync(join(root.home, ".fx", "themes", "marker-dark.json"), JSON.stringify({
            name: "Marker Dark",
            type: "dark",
            colors: { diff_added_marker: "#30A46C", diff_removed_marker: "#E5484D" },
          }));
          writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({
            sandbox: "none",
            permission_mode: "ask",
            permission: {},
            theme: "marker-dark",
          }));
        }
        const gateway = startFakeGateway([
          toolCall(`${selection}_marker`, "edit_file", {
            path: "marker.txt",
            old_string: "before\n",
            new_string: "after\n",
          }),
          finalText(`${selection} marker complete`),
        ]);
        const { session, stderrPath } = await launch(root, gateway, {}, {
          FX_THEME: selection === "pinned" ? "dark" : undefined,
          NO_COLOR: undefined,
          COLORTERM: undefined,
          TERM_PROGRAM: "Apple_Terminal",
          COLORFGBG: "15;0",
        });

        await session.sendText("Edit the marker fixture.");
        await waitForFileApproval(session, { required: ["marker.txt", "after"] });
        await decide(session, 1);
        await session.waitForText(`${selection} marker complete`, TIMEOUT);
        expect(readFileSync(target, "utf8")).toBe("after\n");
        const scrollback = await session.captureFullScrollbackEscapes();
        // The file name links to the file, so the match skips the link.
        const row = scrollback.split("\n").find((line) => {
          const text = line.replace(/\x1b\]8;[^\x07\x1b]*(?:\x07|\x1b\\)/g, "");
          return text.includes("Edited marker.txt") && text.includes("+1") && text.includes("-1");
        });
        expect(row).toBeDefined();
        if (selection === "default") {
          expect(row).not.toContain("\x1b[38;5;71m");
          expect(row).not.toContain("\x1b[38;5;167m");
        } else {
          expect(row).toContain("\x1b[38;5;71m+1");
          expect(row).toContain("\x1b[38;5;167m-1");
        }
        expectCleanStderr(stderrPath);
        await session.kill();
        activeSession = null;
      }
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "an edit row keeps its counts when a long file name is clipped",
    async () => {
      const width = 80;
      const root = createIsolatedRoot();
      const relativePath =
        "packages/render-pipeline/transcript-projection/grouped-rows/edit-row-fixture-with-a-file-name-much-too-long-for-an-eighty-column-row.txt";
      const target = join(root.workspace, relativePath);
      mkdirSync(join(target, ".."), { recursive: true });
      writeFileSync(target, "one\ntwo\n");
      const gateway = startFakeGateway([
        toolCall("first_long_edit", "edit_file", {
          path: relativePath,
          old_string: "one\n",
          new_string: "uno\n",
        }),
        toolCall("second_long_edit", "edit_file", {
          path: relativePath,
          old_string: "two\n",
          new_string: "dos\n",
        }),
        finalText("long path edits complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway, { width }, {
        FX_PERMISSION_MODE: "full-access",
        FX_THEME: "dark",
        NO_COLOR: undefined,
        COLORTERM: undefined,
        TERM_PROGRAM: "Apple_Terminal",
        COLORFGBG: "15;0",
      });

      await session.sendText("Edit the long path fixture twice.");
      // Both edits change one file, so they share one row, which is the
      // group's line. It shows the file by name, not its path.
      await session.waitForPane(
        (pane) => pane.includes("long path edits complete") && /^● Edited edit-row-fixture/m.test(pane),
        TIMEOUT,
      );
      expect(readFileSync(target, "utf8")).toBe("uno\ndos\n");

      const grid = await session.capturePaneGrid();
      const rows = grid.filter((line) => line.startsWith("● Edited edit-row-fixture"));
      expect(rows).toHaveLength(1);
      expect([...rows[0]!.trimEnd()].length).toBeLessThanOrEqual(width);
      // The name clips; the added-up counts and the merge note stay.
      expect(rows[0]!.trimEnd()).toMatch(/^● Edited edit-row-fixture\S*… \+2\/-2 · 2 edits$/);
      expect(grid.some((line) => line.includes("packages/"))).toBe(false);

      const escapes = await session.capturePaneEscapes();
      // The counts keep their colors after the clipped name.
      const styledRows = escapes.split("\n").filter((line) => line.includes("Edited ") && line.includes("edit-row-fixture"));
      expect(styledRows).toHaveLength(1);
      expect(styledRows[0]).toContain("\x1b[38;5;71m+2");
      expect(styledRows[0]).toContain("\x1b[38;5;167m-2");
      expectCleanStderr(stderrPath);
      await session.kill();
      activeSession = null;
    },
    60_000,
  );

  test(
    "file session grant reuses the canonical target without a second prompt",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "granted.txt");
      const gateway = startFakeGateway([
        toolCall("grant_first", "write_file", {
          path: "granted.txt",
          content: "first\n",
        }),
        finalText("first grant complete"),
        toolCall("grant_second", "write_file", {
          path: "granted.txt",
          content: "second\n",
        }),
        finalText("second grant complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the granted fixture.");
      const approval = await waitForFileApproval(session);
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });
      await decide(session, 2);
      await session.waitForReplyAndTurnEnd("first grant complete", TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe("first\n");

      await session.sendText("Update the granted fixture.");
      const settled = await session.waitForText("second grant complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe("second\n");
      expect(gateway.requests).toHaveLength(4);
      expect(gateway.requests[3]!.body).toContain("wrote granted.txt (7 bytes)");
      expect(settled).not.toContain(APPLY_QUESTION);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "keeps each expanded file diff matched to its Ctrl-O detail",
    async () => {
      const root = createIsolatedRoot();
      const firstLines = Array.from(
        { length: 120 },
        (_, index) => `CTRL_O_FIRST_${String(index + 1).padStart(3, "0")}`,
      );
      const secondLines = Array.from(
        { length: 60 },
        (_, index) => `CTRL_O_SECOND_${String(index + 1).padStart(3, "0")}`,
      );
      const gateway = startFakeGateway([
        toolCall("ctrl_o_first", "write_file", {
          path: "first.txt",
          content: `${firstLines.join("\n")}\n`,
        }),
        finalText("CTRL_O_FIRST_DONE"),
        toolCall("ctrl_o_second", "write_file", {
          path: "second.txt",
          content: `${secondLines.join("\n")}\n`,
        }),
        finalText("CTRL_O_SECOND_DONE"),
      ]);
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      activeSession = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: root.workspace,
        env: { ...gatewayEnv(root, gateway), FX_DEBUG_RECORD: "1" },
        stderrPath,
        width: 180,
        height: 40,
      });
      const session = activeSession;

      await session.waitForText("visual terminal capture:", TIMEOUT);
      const recording = (await session.capturePaneGrid()).join("\n");
      const tapePath = recording.match(
        /visual terminal capture:\s*(\S+\.fxtape)/,
      )?.[1];
      if (!tapePath) {
        throw new Error(`recording path was not printed:\n${recording}`);
      }
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Create the first Ctrl-O file fixture.");
      await waitForFileApproval(session, {
        required: ["CTRL_O_FIRST_120"],
      });
      await decide(session, 1);
      await session.waitForReplyAndTurnEnd("CTRL_O_FIRST_DONE", TIMEOUT);

      await session.sendText("Create the second Ctrl-O file fixture.");
      await waitForFileApproval(session, {
        required: ["CTRL_O_SECOND_060"],
      });
      await decide(session, 1);
      await session.waitForReplyAndTurnEnd("CTRL_O_SECOND_DONE", TIMEOUT);
      expect(readFileSync(join(root.workspace, "first.txt"), "utf8")).toBe(
        `${firstLines.join("\n")}\n`,
      );
      expect(readFileSync(join(root.workspace, "second.txt"), "utf8")).toBe(
        `${secondLines.join("\n")}\n`,
      );

      const compactGrid = await session.capturePaneGrid();
      const compactScrollback = await session.captureFullScrollback();
      expect(compactScrollback).toContain("Wrote first.txt +120");
      expect(compactScrollback).toContain("Wrote second.txt +60");
      expect(compactScrollback).not.toContain("CTRL_O_FIRST_060");

      await session.sendKeys("C-o");
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      // Page to the tail of the second diff; the page count varies with
      // session and network record height at the top of the transcript.
      let fullSecond = await session.capturePane();
      for (let page = 0; page < 24 && !fullSecond.includes("CTRL_O_SECOND_060"); page += 1) {
        await session.sendHexBytes(["1b", "5b", "36", "7e"]);
        await Bun.sleep(50);
        fullSecond = await session.capturePane();
      }
      expect(fullSecond).toContain("CTRL_O_SECOND_060");
      expect(fullSecond).not.toContain("omitted");
      expect(fullSecond).not.toContain('"content":"CTRL_O_SECOND');
      let fullFirst = await session.capturePane();
      for (let page = 0; page < 20 && !fullFirst.includes("CTRL_O_FIRST_120"); page += 1) {
        await session.sendHexBytes(["1b", "5b", "35", "7e"]);
        await Bun.sleep(50);
        fullFirst = await session.capturePane();
      }
      expect(fullFirst).toContain("CTRL_O_FIRST_120");
      expect(fullFirst).not.toContain("omitted");
      expect(fullFirst).not.toContain('"content":"CTRL_O_FIRST');
      let fullHead = await session.capturePane();
      for (let page = 0; page < 20 && !fullHead.includes("CTRL_O_FIRST_001"); page += 1) {
        await session.sendHexBytes(["1b", "5b", "35", "7e"]);
        await Bun.sleep(50);
        fullHead = await session.capturePane();
      }
      await session.waitForText("CTRL_O_FIRST_001", TIMEOUT);

      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      expect(normalizeVolatileStatusRows(
        await session.waitForStableGrid(compactGrid, normalizeVolatileStatusRows, TIMEOUT),
      )).toEqual(
        normalizeVolatileStatusRows(compactGrid),
      );
      expectCleanStderr(stderrPath);

      const replay = await runFx(["replay", tapePath, "--frames"], {
        cwd: root.workspace,
        env: { HOME: root.home },
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("CTRL_O_FIRST_001");
      expect(replay.stdout).toContain("CTRL_O_SECOND_060");
    },
    90_000,
  );

  test(
    "wraps file diff continuations inside their gutters",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "wrapped.txt");
      const oldLine = `const wrapped_value = "${"A".repeat(180)}OLD_WRAP_TAIL";\n`;
      const newLine = `const wrapped_value = "${"B".repeat(180)}NEW_WRAP_TAIL";\n`;
      writeFileSync(target, oldLine);
      const gateway = startFakeGateway([
        toolCall("wrap_diff", "edit_file", {
          path: "wrapped.txt",
          old_string: oldLine,
          new_string: newLine,
        }),
        finalText("WRAP_DIFF_COMPLETE"),
      ]);
      const tapePath = join(root.root, "diff-wrap.fxtape");
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 72, height: 40 },
        { FX_RECORD: tapePath },
      );

      await session.sendText("Replace the wrapped fixture value.");
      await waitForFileApproval(session, {
        required: ["OLD_WRAP_TAIL", "NEW_WRAP_TAIL"],
      });
      await decide(session, 1);
      await session.waitForReplyAndTurnEnd("WRAP_DIFF_COMPLETE", TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe(newLine);

      const inline = await session.captureFullScrollback();
      expect(inline).not.toContain("OLD_WRAP_TAIL");
      expect(inline).not.toContain("NEW_WRAP_TAIL");

      await session.sendKeys("C-o");
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      const full = await session.capturePane();
      expectDiffSentinelOnRail(full, "OLD_WRAP_TAIL");
      expectDiffSentinelOnRail(full, "NEW_WRAP_TAIL");

      await session.resizeWindow(56, 40, 500);
      await session.waitForText("OLD_WRAP_TAIL", TIMEOUT);
      const narrow = await session.capturePane();
      expectDiffSentinelOnRail(narrow, "OLD_WRAP_TAIL");
      expectDiffSentinelOnRail(narrow, "NEW_WRAP_TAIL");

      await session.resizeWindow(100, 40, 500);
      await session.waitForText("OLD_WRAP_TAIL", TIMEOUT);
      const wide = await session.capturePane();
      expectDiffSentinelOnRail(wide, "OLD_WRAP_TAIL");
      expectDiffSentinelOnRail(wide, "NEW_WRAP_TAIL");

      expect(session.isAlive()).toBe(true);
      expectCleanStderr(stderrPath);
      const replay = await runFx(["replay", tapePath, "--frames"], {
        cwd: root.workspace,
        env: { HOME: root.home },
      });
      expect(replay.code).toBe(0);
      expect(replay.stderr).toBe("");
      expect(replay.stdout).toContain("NEW_WRAP_TAIL");
    },
    90_000,
  );

  test(
    "a wrapped diff row's gutter keeps the terminal's background under a theme that highlights changed words",
    async () => {
      // The gutter test above runs under a theme with no word background, so
      // it cannot tell whether the gutter takes the text's styles. Geist draws
      // changed words on a background, which a continuation's bar and indent must not take,
      // while the wrapped word keeps it.
      const root = createIsolatedRoot();
      const target = join(root.workspace, "highlighted.txt");
      const oldLine = `const wrapped_value = "${"A".repeat(180)}OLD_WRAP_TAIL";\n`;
      const newLine = `const wrapped_value = "${"B".repeat(180)}NEW_WRAP_TAIL";\n`;
      writeFileSync(target, oldLine);
      const gateway = startFakeGateway([
        toolCall("highlighted_diff", "edit_file", {
          path: "highlighted.txt",
          old_string: oldLine,
          new_string: newLine,
        }),
        finalText("HIGHLIGHTED_DIFF_COMPLETE"),
      ]);
      const { session, stderrPath } = await launch(
        root,
        gateway,
        { width: 72, height: 40 },
        { FX_THEME: "geist", NO_COLOR: undefined },
      );

      await session.sendText("Replace the highlighted fixture value.");
      await waitForFileApproval(session, { required: ["OLD_WRAP_TAIL", "NEW_WRAP_TAIL"] });
      await decide(session, 1);
      await session.waitForReplyAndTurnEnd("HIGHLIGHTED_DIFF_COMPLETE", TIMEOUT);
      await session.sendKeys("C-o");
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);

      const rows = captureBackgrounds(await session.capturePaneEscapes());
      const text = (cells: { char: string }[]) => cells.map((cell) => cell.char).join("");
      for (const [marker, letter] of [["-", "A"], ["+", "B"]] as const) {
        // The diff row's first row: its gutter's background, and the word
        // background where the changed word starts.
        const first = rows.find((cells) => new RegExp(`^  │ +\\d+ \\${marker} const wrapped_value`).test(text(cells)));
        expect(first).toBeDefined();
        const gutterBg = first![2].bg;
        const wordBg = first![text(first!).indexOf(letter)].bg;
        expect(wordBg).not.toBe(gutterBg);
        // Its continuation rows: the bar and the indent on the gutter's
        // background, and the wrapped word on the word background.
        const continuations = rows.filter((cells) => new RegExp(`^  │ +${letter}`).test(text(cells)));
        expect(continuations.length).toBeGreaterThan(0);
        for (const cells of continuations) {
          const start = text(cells).indexOf(letter);
          for (const cell of cells.slice(0, start)) expect(cell.bg).toBe(gutterBg);
          expect(cells[start].bg).toBe(wordBg);
        }
      }

      expect(session.isAlive()).toBe(true);
      expectCleanStderr(stderrPath);
    },
    90_000,
  );

  test(
    "edit preflight failure shows the exact mismatch",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "preflight.txt");
      writeFileSync(target, "before\n");
      const gateway = startFakeGateway([
        toolCall("edit_preflight_failure", "edit_file", {
          path: "preflight.txt",
          old_string: "missing",
          new_string: "after",
        }),
        finalText("edit failure handled"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Attempt the requested edit once.");
      const settled = await session.waitForReplyAndTurnEnd("edit failure handled", TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      // The row says the edit tool's reason in plain words.
      expect(scrollback).toContain("Couldn't edit preflight.txt · text not found");
      expect(scrollback).not.toContain("preflight failed");
      expect(settled).not.toContain(APPLY_QUESTION);
      expect(readFileSync(target, "utf8")).toBe("before\n");
      expect(gateway.requests).toHaveLength(2);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "search preflight failure shows the target resolution reason",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        toolCall("grep_preflight_failure", "grep_files", {
          pattern: "upgrade",
          path: "missing-map/behavior-index",
        }),
        finalText("search failure handled"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Search the generated map once.");
      const settled = await session.waitForReplyAndTurnEnd("search failure handled", TIMEOUT);
      const scrollback = await session.captureFullScrollback();

      expect(scrollback).toContain(
        "Path not found: missing-map/behavior-index",
      );
      expect(scrollback).not.toContain("preflight failed");
      expect(settled).not.toContain(APPLY_QUESTION);
      expect(gateway.requests).toHaveLength(2);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "persistent session reevaluates every write and edit turn",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "demo.txt");
      const turns: Array<{
        prompt: string;
        tool: "write_file" | "edit_file";
        input: Record<string, string>;
        expectedContent: string;
        approval?: { choice: 1 | 3; lines: string[] };
        noop?: true;
      }> = [
        {
          prompt: "Turn 1: create demo.txt.",
          tool: "write_file",
          input: { path: "demo.txt", content: "alpha\nbeta\n" },
          expectedContent: "alpha\nbeta\n",
          approval: { choice: 1, lines: ["+ alpha", "+ beta"] },
        },
        {
          prompt: "Turn 2: write the same content again.",
          tool: "write_file",
          input: { path: "demo.txt", content: "alpha\nbeta\n" },
          expectedContent: "alpha\nbeta\n",
          noop: true,
        },
        {
          prompt: "Turn 3: change beta to gamma with write_file.",
          tool: "write_file",
          input: { path: "demo.txt", content: "alpha\ngamma\n" },
          expectedContent: "alpha\ngamma\n",
          approval: { choice: 1, lines: ["- beta", "+ gamma"] },
        },
        {
          prompt: "Turn 4: change gamma to delta with edit_file.",
          tool: "edit_file",
          input: { path: "demo.txt", old_string: "gamma", new_string: "delta" },
          expectedContent: "alpha\ndelta\n",
          approval: { choice: 1, lines: ["- gamma", "+ delta"] },
        },
        {
          prompt: "Turn 5: deny changing alpha to ALPHA with edit_file.",
          tool: "edit_file",
          input: { path: "demo.txt", old_string: "alpha", new_string: "ALPHA" },
          expectedContent: "alpha\ndelta\n",
          approval: { choice: 3, lines: ["- alpha", "+ ALPHA"] },
        },
      ];
      const responses = turns.flatMap((turn, index) => [
        toolCall(`turn_${index + 1}`, turn.tool, turn.input),
        finalText(`turn ${index + 1} complete`),
      ]);
      const gateway = startFakeGateway(responses);
      const { session, stderrPath } = await launch(root, gateway);

      for (const [index, turn] of turns.entries()) {
        const before = turn.noop ? statSync(target, { bigint: true }) : null;
        await session.sendText(turn.prompt);
        if (turn.approval) {
          const approval = await waitForFileApproval(session, {
            required: turn.approval.lines,
          });
          expectApprovalControls(approval, {
            scope: "workspace file access for this session",
          });
          await decide(session, turn.approval.choice);
        }
        const settled = await session.waitForText(
          `turn ${index + 1} complete`,
          TIMEOUT,
        );
        expect(readFileSync(target, "utf8")).toBe(turn.expectedContent);
        if (before) {
          const after = statSync(target, { bigint: true });
          expect(after.ino).toBe(before.ino);
          expect(after.mtimeNs).toBe(before.mtimeNs);
          expect(gateway.requests[index * 2 + 1]!.body).toContain(
            "already contains the requested content",
          );
          expect(settled).toContain("No changes to demo.txt");
        }
      }

      expect(gateway.requests).toHaveLength(turns.length * 2);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "consolidated tool calls cross the Gateway transport buffer",
    async () => {
      const root = createIsolatedRoot();
      const controlTarget = join(root.workspace, "consolidated-control.txt");
      const largeTarget = join(root.workspace, "consolidated-large.txt");
      const gateway = startFakeGateway([
        toolCall("consolidated_control", "write_file", {
          path: "consolidated-control.txt",
          content: "x".repeat(192 * 1024),
        }),
        finalText("consolidated control complete"),
        toolCall("consolidated_large", "write_file", {
          path: "consolidated-large.txt",
          content: "x".repeat(300 * 1024),
        }),
        finalText("consolidated large complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the consolidated control fixture.");
      let pane = await waitForFileApproval(session, {
        required: ["consolidated-control.txt"],
      });
      expectApprovalControls(pane, {
        scope: "workspace file access for this session",
      });
      expect(gateway.requests).toHaveLength(1);
      expect(existsSync(controlTarget)).toBe(false);
      await decide(session, 3);
      await session.waitForReplyAndTurnEnd("consolidated control complete", TIMEOUT);

      await session.sendText("Create the consolidated large fixture.");
      pane = await waitForFileApproval(session, {
        required: ["consolidated-large.txt"],
      });
      expectApprovalControls(pane, {
        scope: "workspace file access for this session",
      });
      expect(pane).toContain(APPLY_QUESTION);
      expect(pane).toContain("consolidated-large.txt");
      expect(gateway.requests).toHaveLength(3);
      expect(existsSync(largeTarget)).toBe(false);
      await decide(session, 3);
      await session.waitForText("consolidated large complete", TIMEOUT);

      expect(existsSync(controlTarget)).toBe(false);
      expect(existsSync(largeTarget)).toBe(false);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );

  test(
    "maximum-size chunked write stays reviewable and commits exact bytes",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "maximum.txt");
      const content = nonRepeatingText(4 * 1024 * 1024, 1);
      const expectedHash = createHash("sha256").update(content).digest("hex");
      const gateway = startFakeGateway([
        chunkedWriteToolCall("maximum_write", "maximum.txt", content),
        finalText("The maximum-size write completed successfully."),
        finalText("maximum write complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the maximum-size fixture.");
      const approval = await waitForFileApproval(session, {
        timeoutMs: MAXIMUM_WRITE_TIMEOUT,
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });
      expect(existsSync(target)).toBe(false);

      await decide(session, 1);
      await session.waitForText("maximum write complete", MAXIMUM_WRITE_TIMEOUT);

      expect(statSync(target).size).toBe(content.length);
      expect(fileHash(target)).toBe(expectedHash);
      expect(gateway.requests).toHaveLength(3);
      expectCleanStderr(stderrPath);
    },
    MAXIMUM_WRITE_TIMEOUT + 30_000,
  );

  test(
    "oversized chunked write fails before approval without touching disk",
    async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "oversized.txt");
      const content = nonRepeatingText(4 * 1024 * 1024 + 1, 2);
      const gateway = startFakeGateway([
        chunkedWriteToolCall("oversized_write", "oversized.txt", content),
        finalText("The oversized write was rejected before execution."),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the oversized fixture.");
      const settled = await session.waitForText(
        "The oversized write was rejected before execution.",
        60_000,
      );

      expect(settled).not.toContain(APPLY_QUESTION);
      expect(existsSync(target)).toBe(false);
      expect(gateway.requests).toHaveLength(2);
      const followUpBody = gateway.requests[1]!.body;
      expect(Buffer.byteLength(followUpBody)).toBeLessThan(256 * 1024);
      expect(followUpBody).toContain("oversized.txt");
      expect(followUpBody).toContain("omitted");
      expect(followUpBody).not.toContain("compacted_conversation");
      expectCleanStderr(stderrPath);
    },
    90_000,
  );

  test(
    "hostile path stays encoded through approval transcript changes and undo",
    async () => {
      const root = createIsolatedRoot();
      const hostileName = "name\x1b]2;FX_PWN\x07\nfile.txt";
      const encodedName = "name\\x1b]2;FX_PWN\\x07\\x0afile.txt";
      const target = join(root.workspace, hostileName);
      const gateway = startFakeGateway([
        toolCall("hostile_write", "write_file", {
          path: hostileName,
          content: "hostile\n",
        }),
        finalText("hostile write complete"),
      ]);
      const { session, stderrPath } = await launch(root, gateway);

      await session.sendText("Create the hostile fixture.");
      const approval = await waitForFileApproval(session, {
        required: [encodedName, "+ hostile"],
      });
      expectApprovalControls(approval, {
        scope: "workspace file access for this session",
      });
      expect(approval).toContain(encodedName);
      expect(approval).toContain("+ hostile");
      expect(existsSync(target)).toBe(false);
      await decide(session, 1);
      let settled = await session.waitForReplyAndTurnEnd("hostile write complete", TIMEOUT);

      expect(readFileSync(target, "utf8")).toBe("hostile\n");
      expect(settled).toContain(encodedName);
      expect(settled).not.toContain("\x1b]2;FX_PWN\x07");

      await session.sendText("/undo");
      settled = await session.waitForText("Deleted", TIMEOUT);
      expect(settled).toContain(encodedName);
      expect(settled).not.toContain("\x1b]2;FX_PWN\x07");
      expect(existsSync(target)).toBe(false);
      expectCleanStderr(stderrPath);
    },
    TIMEOUT,
  );
});

/// CPU seconds `pid` has used, from `/proc` on Linux and `ps` elsewhere.
function cpuSeconds(pid: number): number {
  try {
    const fields = readFileSync(`/proc/${pid}/stat`, "utf8").split(") ")[1]!.split(" ");
    return (Number(fields[11]) + Number(fields[12])) / 100;
  } catch {
    const time = execFileSync("ps", ["-o", "time=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim();
    return time.split(":").reduce((total, part) => total * 60 + Number(part), 0);
  }
}

async function waitForTrace(path: string, done: (trace: string) => boolean, what: string, timeoutMs = TIMEOUT) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (done(readFileSync(path, "utf8"))) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${what}.`);
}

/// A file whose approval screen, on a 240x72 terminal, is over 16 KiB.
const LARGE_APPROVAL_FILE = Array.from({ length: 100 }, (_, i) =>
  `export const msg_${String(i + 1).padStart(3, "0")} = "${"café naïve résumé 日本語テスト ".repeat(8)}"; // line ${i + 1}`
).join("\n") + "\n";

/// fx in its own tmux server, so a test can stop the terminal's reader, with
/// only the environment the test gives it (no tmux variables, so fx treats
/// the pane as the terminal `TERM` names).
/// Sets the window size of the pane's terminal directly: stty would wait for
/// a full output buffer to drain.
function setPaneWindow(paneTty: string, cols: number, rows: number) {
  execFileSync("python3", ["-c", `import fcntl, os, struct, sys, termios; fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK); fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ${rows}, ${cols}, 0, 0)); os.close(fd)`, paneTty]);
}

/// The fx process the pane started: the pane's own process runs fx's
/// command line, so fx may be its child.
function fxProcessUnder(panePid: number): number {
  const rows = execFileSync("ps", ["-A", "-o", "pid=,ppid=,comm="], { encoding: "utf8", timeout: 10_000 })
    .split("\n")
    .map((line) => line.trim().split(/\s+/))
    .filter((cols) => cols.length >= 3)
    .map(([pid, ppid, comm]) => ({ pid: Number(pid), ppid: Number(ppid), comm: basename(comm!) }));
  let level = [panePid];
  while (level.length > 0) {
    const found = rows.find((row) => level.includes(row.pid) && row.comm === "fx");
    if (found) return found.pid;
    level = rows.filter((row) => level.includes(row.ppid)).map((row) => row.pid);
  }
  throw new Error(`No fx process under pane process ${panePid}.`);
}

async function launchOwnServer(
  root: IsolatedRoot,
  gateway: ReturnType<typeof startFakeGateway>,
  size: { width: number; height: number },
  env: Record<string, string>,
  nonblocking: boolean,
) {
  const stderrPath = join(root.root, "stderr.log");
  writeFileSync(stderrPath, "");
  const socketName = `fx-permissions-busy-${process.pid}-${Date.now()}`;
  const fxEnv: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    TERM: "xterm-256color",
    TMPDIR: root.root,
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    ...Object.fromEntries(Object.entries(gatewayEnv(root, gateway)).filter((entry): entry is [string, string] => entry[1] !== undefined)),
    ...env,
  };
  const launcher = nonblocking ? `/usr/bin/perl -e ${shellQuote(NONBLOCKING_TTY)} ` : "";
  activeSession = await TmuxSession.create({
    cmd: `/usr/bin/env -i ${Object.entries(fxEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${launcher}${shellQuote(FX_BIN)}`,
    cwd: root.workspace,
    env: { HOME: root.home, FX_SOUND: "0" },
    stderrPath,
    isolated: true,
    socketName,
    width: size.width,
    height: size.height,
  });
  await activeSession.waitForComposer(TIMEOUT);
  const session = activeSession;
  const tmux = (args: string[]) => session.run(args, { encoding: "utf8" }).trim();
  return {
    session: activeSession,
    stderrPath,
    serverPid: Number(tmux(["display-message", "-p", "#{pid}"])),
    fxPid: Number(tmux(["display-message", "-p", "-t", activeSession.name, "#{pane_pid}"])),
    paneTty: tmux(["display-message", "-p", "-t", activeSession.name, "#{pane_tty}"]),
  };
}

describe.skipIf(!tmuxAvailable())("TUI file approval on a large or busy terminal", () => {
  test("an approval screen over 16 KiB opens on an idle terminal, and approving it writes the file", async () => {
    // 260x85 of plain ASCII and 240x72 with three-byte characters: each
    // screen is a paint of more than 16 KiB.
    const cases = [
      { width: 260, height: 85, content: Array.from({ length: 120 }, (_, i) => `export const row_${i} = "${"abcdefghij".repeat(20)}";`).join("\n") + "\n" },
      { width: 240, height: 72, content: LARGE_APPROVAL_FILE },
    ];
    for (const size of cases) {
      const root = createIsolatedRoot();
      const tracePath = join(root.root, "trace.log");
      writeFileSync(tracePath, "");
      const gateway = startFakeGateway([
        toolCall("write_big", "write_file", { path: "big.ts", content: size.content }),
        finalText("BIG_WRITE_DONE"),
      ]);
      const { session, stderrPath } = await launch(root, gateway, size, {
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "permission,terminal",
      });
      try {
        await session.sendText("Create big.ts");
        await waitForFileApproval(session);
        expect(readFileSync(tracePath, "utf8")).not.toContain("approval_screen_failed");
        await session.sendKeys("1");
        await session.waitForText("BIG_WRITE_DONE", TIMEOUT);
        expect(readFileSync(join(root.workspace, "big.ts"), "utf8")).toBe(size.content);
        expectCleanStderr(stderrPath);
      } finally {
        await session.kill();
        activeSession = null;
      }
    }
  }, TIMEOUT * 4);

  test("an approval that arrives while the terminal is stopped stays open, paints once it reads, and fx sleeps meanwhile", async () => {
    // The terminal's buffer is filled from outside while its reader is
    // stopped, then the tool call asks for approval: the screen waits for
    // the terminal, the request stays open (a busy terminal never decides
    // it), and fx does not spin. The reply is short, so the stall cuts no
    // history append.
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    writeFileSync(tracePath, "");
    let filled!: () => void;
    const terminalFilled = new Promise<void>((resolve) => { filled = resolve; });
    let served = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      // Only the turn's own requests carry its tools; a title request gets a
      // short reply.
      if (!body.includes('"write_file"')) return finalText("Big file");
      served++;
      if (served === 1) {
        await terminalFilled;
        return toolCall("write_big", "write_file", { path: "big.ts", content: LARGE_APPROVAL_FILE });
      }
      return finalText("BUSY_WRITE_DONE");
    });
    gateways.push(gateway);
    const scopes = "permission,terminal,frame_commit";
    const { session, stderrPath, serverPid, fxPid, paneTty } = await launchOwnServer(root, gateway, { width: 240, height: 72 }, {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: scopes,
    }, true);
    let filler: ReturnType<typeof Bun.spawn> | undefined;
    try {
      await session.sendText("Create big.ts");
      await session.waitForPane(() => served >= 1, TIMEOUT);
      // Only what fx traces after the reader stops counts below.
      const { stoppedAt } = await stopBusyReader(serverPid, () => readFileSync(tracePath, "utf8"), scopes);
      let cpu = 0;
      try {
        // Fills what the terminal can hold; the write waits for the reader.
        filler = Bun.spawn(["sh", "-c", `head -c 1048576 /dev/zero | tr '\\0' ' ' > ${shellQuote(paneTty)}`], { stdout: "ignore", stderr: "ignore" });
        // The terminal is full once a frame of the turn's working row meets
        // WouldBlock; only then does the approval arrive.
        await waitForTrace(tracePath, (trace) => trace.slice(stoppedAt).includes("WouldBlock"), "a frame the full terminal refused");
        filled();
        await waitForTrace(tracePath, (trace) => trace.slice(stoppedAt).includes("event=permission_requested"), "the approval request while the terminal is full");
        const before = cpuSeconds(fxPid);
        await Bun.sleep(3000);
        cpu = cpuSeconds(fxPid) - before;
        // Only the bytes already in the terminal's buffer go out before fx's.
        filler.kill();
        await filler.exited;
      } finally {
        filled();
        process.kill(serverPid, "SIGCONT");
      }
      expect(cpu).toBeLessThan(0.5);
      await waitForFileApproval(session, { timeoutMs: TIMEOUT * 2 });
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).not.toContain("approval_screen_failed");
      // The paint is larger than one write of the busy terminal: it was cut,
      // and its rest went out after the rows the terminal took.
      expect(trace).toContain("screen paint cut");
      expect(existsSync(join(root.workspace, "big.ts"))).toBe(false);
      await session.sendKeys("1");
      await session.waitForText("BUSY_WRITE_DONE", TIMEOUT);
      expect(readFileSync(join(root.workspace, "big.ts"), "utf8")).toBe(LARGE_APPROVAL_FILE);
      expectCleanStderr(stderrPath);
    } finally {
      filled();
      filler?.kill();
      await session.kill();
      activeSession = null;
    }
  }, TIMEOUT * 6);

  test("a resize while a large approval paint is cut resets once, and the paint then finishes at the new size", async () => {
    // The approval arrives while the terminal's reader is stopped, so its
    // paint is cut, and fx's terminal is resized before it reads again.
    // The resize requests one reset; after it, the approval paint, larger
    // than one write, goes on from the rows the terminal took until it is
    // whole. It never starts again from its first byte on every loop pass.
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    writeFileSync(tracePath, "");
    let filled!: () => void;
    const terminalFilled = new Promise<void>((resolve) => { filled = resolve; });
    let served = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      if (!body.includes('"write_file"')) return finalText("Big file");
      served++;
      if (served === 1) {
        await terminalFilled;
        return toolCall("write_big", "write_file", { path: "big.ts", content: LARGE_APPROVAL_FILE });
      }
      return finalText("RESIZED_WRITE_DONE");
    });
    gateways.push(gateway);
    const scopes = "permission,terminal,frame_commit,resize";
    const { session, stderrPath, serverPid, paneTty } = await launchOwnServer(root, gateway, { width: 240, height: 72 }, {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: scopes,
    }, true);
    try {
      await session.sendText("Create big.ts");
      await session.waitForPane(() => served >= 1, TIMEOUT);
      let resizedAt = 0;
      const { stoppedAt } = await stopBusyReader(serverPid, () => readFileSync(tracePath, "utf8"), scopes);
      try {
        // The approval paint itself fills the stopped terminal's buffer, and
        // the terminal takes only its first part: the paint is cut.
        filled();
        await waitForTrace(tracePath, (trace) => /screen paint cut bytes=\d+ resumed_at=0 accepted_bytes=[1-9]/.test(trace.slice(stoppedAt)), "the approval paint the stopped terminal cut");
        // fx's terminal is resized while the paint is cut. The window size is
        // set directly: stty would wait for the full buffer to drain.
        resizedAt = readFileSync(tracePath, "utf8").length;
        execFileSync("python3", ["-c", "import fcntl, os, struct, sys, termios; fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK); fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 70, 236, 0, 0)); os.close(fd)", paneTty]);
        await waitForTrace(tracePath, (trace) => /\[resize\] apply .*settled=true/.test(trace.slice(resizedAt)), "fx's settled resize while the paint is cut");
      } finally {
        filled();
        process.kill(serverPid, "SIGCONT");
      }
      await waitForFileApproval(session, { timeoutMs: TIMEOUT * 2 });
      await session.sendKeys("1");
      await session.waitForText("RESIZED_WRITE_DONE", TIMEOUT);
      expect(readFileSync(join(root.workspace, "big.ts"), "utf8")).toBe(LARGE_APPROVAL_FILE);
      const afterResize = readFileSync(tracePath, "utf8").slice(resizedAt);
      // One resize settles once, and so requests one reset; the paint starts
      // from its first byte at most once after it, then goes on from the
      // rows the terminal took until it is whole.
      // tmux's own pane keeps 240x72, and a later resize back to it would be
      // a resize of its own, so only the settles to 236x70 count.
      expect(afterResize.match(/\[resize\] apply old=\d+x\d+ new=236x70 .*settled=true/g)?.length ?? 0).toBe(1);
      expect(afterResize.match(/screen paint cut bytes=\d+ resumed_at=0 /g)?.length ?? 0).toBeLessThanOrEqual(1);
      expect(afterResize.match(/screen paint cut dropped bytes=\d+ reason=terminal_reset/g)?.length ?? 0).toBeLessThanOrEqual(1);
      expect(afterResize).not.toContain("approval_screen_failed");
      expectCleanStderr(stderrPath);
    } finally {
      filled();
      await session.kill();
      activeSession = null;
    }
  }, TIMEOUT * 6);

  for (const kind of ["a duplicate signal, then a resize", "a duplicate signal, then the commit", "a resize out and back, then a resize"] as const) {
    test(`while a resize's reset waits behind a cut approval paint, ${kind} keeps that one reset and paints no light frame`, async () => {
      // The settled resize to 236x70 queued its reset, which the stopped
      // terminal cannot commit yet. Signals that come before the commit
      // move that reset; they never drop it, request a second one, or
      // paint a light frame over it.
      const root = createIsolatedRoot();
      const tracePath = join(root.root, "trace.log");
      writeFileSync(tracePath, "");
      let filled!: () => void;
      const terminalFilled = new Promise<void>((resolve) => { filled = resolve; });
      let served = 0;
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"write_file"')) return finalText("Big file");
        served++;
        if (served === 1) {
          await terminalFilled;
          return toolCall("write_big", "write_file", { path: "big.ts", content: LARGE_APPROVAL_FILE });
        }
        return finalText("QUEUED_RESET_DONE");
      });
      gateways.push(gateway);
      const scopes = "permission,terminal,frame_commit,resize,frame_schedule";
      const { session, stderrPath, serverPid, fxPid: panePid, paneTty } = await launchOwnServer(root, gateway, { width: 240, height: 72 }, {
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: scopes,
      }, true);
      const fxPid = fxProcessUnder(panePid);
      const traceLength = () => readFileSync(tracePath, "utf8").length;
      const setWindow = (cols: number, rows: number) => execFileSync("python3", ["-c", `import fcntl, os, struct, sys, termios; fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK); fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', ${rows}, ${cols}, 0, 0)); os.close(fd)`, paneTty]);
      try {
        await session.sendText("Create big.ts");
        await session.waitForPane(() => served >= 1, TIMEOUT);
        let resizedAt = 0;
        let afterQueuedAt = 0;
        const { stoppedAt } = await stopBusyReader(serverPid, () => readFileSync(tracePath, "utf8"), scopes);
        try {
          filled();
          await waitForTrace(tracePath, (trace) => /screen paint cut bytes=\d+ resumed_at=0 accepted_bytes=[1-9]/.test(trace.slice(stoppedAt)), "the approval paint the stopped terminal cut");
          resizedAt = traceLength();
          setWindow(236, 70);
          await waitForTrace(tracePath, (trace) => /\[resize\] apply .*new=236x70 .*settled=true/.test(trace.slice(resizedAt)), "the settled resize that queues the reset");
          afterQueuedAt = traceLength();
          if (kind === "a resize out and back, then a resize") {
            setWindow(232, 69);
            // fx reads 232x69 and its cursor measure ends, unanswered by the
            // stopped terminal, before the size goes back.
            await waitForTrace(tracePath, (trace) => /cursor_measure_(failed|skipped)/.test(trace.slice(afterQueuedAt)), "fx reading the 232x69 size");
            const backAt = traceLength();
            setWindow(236, 70);
            await waitForTrace(tracePath, (trace) => trace.slice(backAt).includes("resize_block end"), "fx handling the size back at 236x70");
          } else {
            process.kill(fxPid, "SIGWINCH");
            await waitForTrace(tracePath, (trace) => /resize_block begin[\s\S]*resize_block end/.test(trace.slice(afterQueuedAt)), "fx handling the duplicate signal");
          }
          if (kind !== "a duplicate signal, then the commit") {
            const lastAt = traceLength();
            setWindow(230, 68);
            await waitForTrace(tracePath, (trace) => /\[resize\] apply .*new=230x68/.test(trace.slice(lastAt)), "fx applying 230x68");
          }
        } finally {
          filled();
          process.kill(serverPid, "SIGCONT");
        }
        await waitForFileApproval(session, { timeoutMs: TIMEOUT * 2 });
        await session.sendKeys("1");
        await session.waitForText("QUEUED_RESET_DONE", TIMEOUT);
        expect(readFileSync(join(root.workspace, "big.ts"), "utf8")).toBe(LARGE_APPROVAL_FILE);
        const trace = readFileSync(tracePath, "utf8");
        expect(trace.slice(afterQueuedAt).match(/\[resize\] apply .*mode=resize_light/g) ?? []).toEqual([]);
        expect(trace.slice(resizedAt).match(/\[resize\] settled_reset_committed/g)?.length ?? 0).toBe(1);
        // One reset was requested: only it dropped the start of the cut paint.
        expect(trace.slice(resizedAt).match(/screen paint cut dropped bytes=\d+ reason=terminal_reset/g)?.length ?? 0).toBeLessThanOrEqual(1);
        expect(trace.slice(resizedAt)).not.toContain("approval_screen_failed");
        expectCleanStderr(stderrPath);
      } finally {
        filled();
        await session.kill();
        activeSession = null;
      }
    }, TIMEOUT * 6);
  }

  test("a live resize, an unreadable size, then the same size again: its reset commits and the next approval answers key 1", async () => {
    // The recovery from the unreadable size settles the resize. Its reset
    // must commit and end the lifecycle, or no approval can be answered.
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    writeFileSync(tracePath, "");
    let served = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      if (!body.includes('"write_file"')) return finalText("Small file");
      served++;
      if (served === 1) return toolCall("write_small", "write_file", { path: "small.ts", content: "export const ok = 1;\n" });
      return finalText("RECOVERED_WRITE_DONE");
    });
    gateways.push(gateway);
    const { session, stderrPath, paneTty } = await launchOwnServer(root, gateway, { width: 160, height: 50 }, {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "permission,terminal,frame_commit,resize,frame_schedule",
    }, false);
    const traceLength = () => readFileSync(tracePath, "utf8").length;
    try {
      let at = traceLength();
      setPaneWindow(paneTty, 120, 40);
      await waitForTrace(tracePath, (trace) => /\[resize\] apply .*new=120x40 .*mode=resize_light/.test(trace.slice(at)), "the light frame of 120x40");
      at = traceLength();
      setPaneWindow(paneTty, 0, 0);
      await waitForTrace(tracePath, (trace) => trace.slice(at).includes("invalid_dimensions"), "the unreadable size");
      at = traceLength();
      setPaneWindow(paneTty, 120, 40);
      await waitForTrace(tracePath, (trace) => trace.slice(at).includes("[resize] settled_reset_committed"), "the commit of the recovery's reset");
      await session.sendText("Create small.ts");
      await waitForFileApproval(session, { timeoutMs: TIMEOUT });
      await session.sendKeys("1");
      await session.waitForText("RECOVERED_WRITE_DONE", TIMEOUT);
      expect(readFileSync(join(root.workspace, "small.ts"), "utf8")).toBe("export const ok = 1;\n");
      expectCleanStderr(stderrPath);
    } finally {
      await session.kill();
      activeSession = null;
    }
  }, TIMEOUT * 4);

  // Each row of this file ends with its own marker, so a row the terminal
  // lost shows as a gap in the markers on screen.
  const MARKED_APPROVAL_FILE = Array.from({ length: 100 }, (_, i) =>
    `export const row_${String(i).padStart(3, "0")} = "${"café 日本語 ".repeat(7)}_RIGHT_HALF_MARKER_${String(i).padStart(3, "0")}_END";`
  ).join("\n") + "\n";

  /// Starts a turn whose approval paint the stopped terminal cuts, runs
  /// `whileStopped` with the terminal still stopped, then lets it read again
  /// and approves. Returns the trace from the first resize on.
  async function resizeWhileApprovalPaintIsCut(whileStopped: (setWindow: (cols: number, rows: number) => void, traceLength: () => number, tracePath: string) => Promise<void>) {
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    writeFileSync(tracePath, "");
    let filled!: () => void;
    const terminalFilled = new Promise<void>((resolve) => { filled = resolve; });
    let served = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      if (!body.includes('"write_file"')) return finalText("Big file");
      served++;
      if (served === 1) {
        await terminalFilled;
        return toolCall("write_big", "write_file", { path: "big.ts", content: MARKED_APPROVAL_FILE });
      }
      return finalText("MARKED_WRITE_DONE");
    });
    gateways.push(gateway);
    const scopes = "permission,terminal,frame_commit,resize,frame_schedule";
    const { session, stderrPath, serverPid, paneTty } = await launchOwnServer(root, gateway, { width: 240, height: 72 }, {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: scopes,
    }, true);
    const traceLength = () => readFileSync(tracePath, "utf8").length;
    try {
      await session.sendText("Create big.ts");
      await session.waitForPane(() => served >= 1, TIMEOUT);
      let resizedAt = 0;
      const { stoppedAt } = await stopBusyReader(serverPid, () => readFileSync(tracePath, "utf8"), scopes);
      try {
        filled();
        await waitForTrace(tracePath, (trace) => /screen paint cut bytes=\d+ resumed_at=0 accepted_bytes=[1-9]/.test(trace.slice(stoppedAt)), "the approval paint the stopped terminal cut");
        resizedAt = traceLength();
        await whileStopped((cols, rows) => setPaneWindow(paneTty, cols, rows), traceLength, tracePath);
      } finally {
        filled();
        process.kill(serverPid, "SIGCONT");
      }
      // The hint row ("esc cancel") is the paint's last row: once it shows,
      // the paint is whole, and every row it painted must be on screen.
      await waitForFileApproval(session, { timeoutMs: TIMEOUT });
      // Key 1 is refused while a resize still settles
      // (`approval_answer_blocked`), so wait for the last one's
      // reset to commit.
      await waitForTrace(tracePath, (trace) => {
        const sinceResize = trace.slice(resizedAt);
        return sinceResize.lastIndexOf("settled_reset_committed") > sinceResize.lastIndexOf("resize_block begin");
      }, "the last resize's reset to commit");
      const markers = (await session.capturePaneGrid()).flatMap((row) => [...row.matchAll(/RIGHT_HALF_MARKER_(\d{3})/g)].map((m) => Number(m[1])));
      expect(markers.length).toBeGreaterThan(10);
      expect(markers).toEqual(Array.from({ length: markers.length }, (_, i) => markers[0]! + i));
      await session.sendKeys("1");
      await session.waitForText("MARKED_WRITE_DONE", TIMEOUT);
      expect(readFileSync(join(root.workspace, "big.ts"), "utf8")).toBe(MARKED_APPROVAL_FILE);
      expectCleanStderr(stderrPath);
      return readFileSync(tracePath, "utf8").slice(resizedAt);
    } finally {
      filled();
      await session.kill();
      activeSession = null;
    }
  }

  // Drives fx on a terminal of its own, which it reads only as the test
  // says, so the approval paint is cut, cut again after the settled resize's
  // reset, and the terminal bounces while that second cut is kept. Prints
  // what fx wrote after the bounce. tmux cannot do this: it reads everything
  // the moment it runs.
  const BOUNCE_DRIVER = String.raw`
import fcntl, json, os, pty, re, select, signal, struct, subprocess, sys, termios, time
fx_bin, cwd, home, trace_path, stderr_path, served_file, gate_file, base_url, chat_url, model, cols, rows = sys.argv[1:13]
def trace():
    with open(trace_path, "r", errors="replace") as f: return f.read()
def wait_trace(at, pattern, what, timeout=15.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if re.search(pattern, trace()[at:]): return
        time.sleep(0.02)
    raise TimeoutError("timed out waiting for " + what + "\n" + trace()[-2000:])
def drain(fd, quiet=0.1, most=None):
    out = bytearray(); deadline = time.monotonic() + quiet
    while time.monotonic() < deadline and (most is None or len(out) < most):
        ready, _, _ = select.select([fd], [], [], 0.02)
        if not ready: continue
        data = os.read(fd, 4096 if most is None else min(4096, most - len(out)))
        if not data: break
        out += data; deadline = time.monotonic() + quiet
    return bytes(out)
def resize(fd, proc, c, r):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", r, c, 0, 0))
    os.kill(proc.pid, signal.SIGWINCH)
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 72, 240, 0, 0))
env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "TMPDIR": os.path.dirname(trace_path), "TERM": "xterm-256color",
       "FX_SOUND": "0", "FX_DISABLE_KEYCHAIN": "1", "FX_E2E_DISABLE_DOTENV": "1", "FX_TEST_SKIP_ONBOARDING": "1",
       "AI_GATEWAY_API_KEY": "fake-file-approval-key", "FX_GATEWAY_BASE_URL": base_url, "FX_GATEWAY_CHAT_URL": chat_url,
       "FX_MODEL": model, "FX_PERMISSION_MODE": "ask", "FX_AUTO_UPGRADE": "0", "FX_TRACE_LOG": trace_path,
       "FX_TRACE_SCOPES": "permission,terminal,frame_commit,resize,frame_schedule"}
nonblocking = "use Fcntl; fcntl(STDOUT, F_SETFL, fcntl(STDOUT, F_GETFL, 0) | O_NONBLOCK); exec @ARGV"
proc = subprocess.Popen(["/usr/bin/perl", "-e", nonblocking, fx_bin], stdin=slave, stdout=slave, stderr=open(stderr_path, "wb"), cwd=cwd, env=env, start_new_session=True)
os.close(slave)
try:
    deadline = time.monotonic() + 15
    while "attempt_end outcome=committed" not in trace() and time.monotonic() < deadline: drain(master, 0.08)
    drain(master)
    os.write(master, b"Create big.ts\r")
    deadline = time.monotonic() + 15
    while not os.path.exists(served_file):
        if time.monotonic() > deadline: raise TimeoutError("the turn never asked for the write")
        drain(master, 0.05)
    drain(master)
    # Nothing reads now: the approval paint fills the terminal and is cut.
    at = len(trace()); open(gate_file, "w").write("go")
    wait_trace(at, r"screen paint cut bytes=\d+ resumed_at=0 accepted_bytes=[1-9]", "the first cut")
    at = len(trace()); resize(master, proc, 236, 70)
    wait_trace(at, r"\[resize\] apply .*new=236x70 .*settled=true", "the settled resize that queues the reset")
    # fx writes no frame to the still full terminal. Free room with one read
    # and wait for the paint fx writes into it; repeat until the terminal
    # cuts that paint with its start kept.
    cut = r"screen paint cut bytes=\d+ resumed_at=\d+ accepted_bytes=\d+ held=(\d+)"
    for _ in range(20):
        at = len(trace())
        if not select.select([master], [], [], 15.0)[0]:
            raise TimeoutError("fx wrote nothing to read for 15 s")
        os.read(master, 4096)
        wait_trace(at, cut, "a paint into the room one read made")
        if re.search(cut, trace()[at:]).group(1) != "0": break
    else:
        raise TimeoutError("no cut that kept bytes")
    at = len(trace()); resize(master, proc, int(cols), int(rows))
    wait_trace(at, r"resize_block begin", "the bounce signal")
    at = len(trace()); resize(master, proc, 236, 70)
    wait_trace(at, r"resize_block begin", "the signal back to 236x70")
    after = bytearray(); deadline = time.monotonic() + 15
    while time.monotonic() < deadline and "Apply this change?" not in after.decode("utf-8", "replace"):
        after += drain(master, 0.1)
    # after holds the kept cut paint still buffered in the PTY at the bounce,
    # then what fx wrote after the bounce (the pre-resize cut was already
    # drained above and may stop before the first marker on a 1 KiB PTY). A
    # paint that starts again clears the screen and writes the kept paint's
    # first row again; a resume past the kept start writes only later rows.
    end = after.find(b"Apply this change?")
    whole = []
    for m in re.finditer(rb"\x1b\[\?25l\x1b\[H\x1b\[2J", after[:end]):
        row = re.compile(rb"_MARKER_(\d{3})_").search(after, m.end(), end)
        if row and after.find(b"\x1b[2J", m.end(), row.start()) < 0: whole.append(int(row.group(1)))
    print(json.dumps({"whole_paint_first_rows": whole}), file=sys.stderr)
    print(json.dumps({"repainted_from_kept_start": len(whole) >= 2 and whole[-1] == whole[0], "approval_shown": end >= 0}))
finally:
    proc.kill(); proc.wait(timeout=5)
`;

  for (const [kind, cols, rows] of [["to 40 columns", 40, 70], ["to 4 rows", 236, 4]] as const) {
    test(`a resize ${kind} and back while the approval paint is cut paints it again from its start`, async () => {
      // The terminal cut or reflowed the rows the kept start painted, so fx
      // must paint the approval screen whole again, never resume past them.
      const root = createIsolatedRoot();
      const tracePath = join(root.root, "trace.log");
      const stderrPath = join(root.root, "stderr.log");
      const servedFile = join(root.root, "served");
      const gateFile = join(root.root, "gate");
      writeFileSync(tracePath, "");
      let served = 0;
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"write_file"')) return finalText("Big file");
        served++;
        if (served === 1) {
          writeFileSync(servedFile, "1");
          while (!existsSync(gateFile)) await Bun.sleep(10);
          return toolCall("write_big", "write_file", { path: "big.ts", content: MARKED_APPROVAL_FILE });
        }
        return finalText("BOUNCE_DONE");
      });
      gateways.push(gateway);
      const env = gatewayEnv(root, gateway);
      // The fake gateway answers on this process's event loop, so the driver
      // runs beside it, not in a call that blocks it.
      const driver = Bun.spawn(["python3", "-c", BOUNCE_DRIVER, FX_BIN, root.workspace, root.home, tracePath, stderrPath, servedFile, gateFile,
        env.FX_GATEWAY_BASE_URL!, env.FX_GATEWAY_CHAT_URL!, env.FX_MODEL!, String(cols), String(rows)], { stdout: "pipe", stderr: "pipe", timeout: TIMEOUT * 4 });
      const [out, err, code] = await Promise.all([new Response(driver.stdout).text(), new Response(driver.stderr).text(), driver.exited]);
      expect({ code, err: code === 0 ? "" : err.slice(-2000) }).toEqual({ code: 0, err: "" });
      expect({ result: JSON.parse(out.trim().split("\n").at(-1)!), err: err.slice(-300) }).toEqual({ result: { repainted_from_kept_start: true, approval_shown: true }, err: expect.any(String) });
      expect(readFileSync(stderrPath, "utf8")).not.toContain("panic");
    }, TIMEOUT * 6);
  }

  test("a burst of resizes while the approval paint is cut ends with the whole approval screen, and key 1 works", async () => {
    // A window drag: each signal drops the kept start and the paint starts
    // again, once per signal. When the signals stop, the paint finishes
    // (`tests/tla/resize_runtime/ResizeLifecycle.tla` SettlesAfterBurst).
    const sizes = [[236, 70], [230, 68], [224, 66], [218, 64], [212, 62]] as const;
    const signals = 20;
    const afterResize = await resizeWhileApprovalPaintIsCut(async (setWindow) => {
      for (let i = 0; i < signals; i++) {
        const [cols, rows] = sizes[i % sizes.length]!;
        setWindow(cols, rows);
      }
      setWindow(236, 70);
    });
    // At most one drop per signal, never one per loop pass.
    expect(afterResize.match(/screen paint cut dropped bytes=\d+ reason=resize/g)?.length ?? 0).toBeLessThanOrEqual(signals + 1);
  }, TIMEOUT * 6);

  test("bytes a stopped terminal could not take go out once it reads again, with nothing on screen changing", async () => {
    // A static approval screen: no frame is due. The terminal's buffer is
    // filled from outside while its reader is stopped, so fx's next
    // progress report (OSC 9;4, every 5 s while it waits) is owed.
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    writeFileSync(tracePath, "");
    const gateway = startFakeGateway([
      toolCall("write_small", "write_file", { path: "small.txt", content: "small\n" }),
      finalText("SMALL_WRITE_DONE"),
    ]);
    const scopes = "permission,terminal";
    const { session, stderrPath, serverPid, paneTty } = await launchOwnServer(root, gateway, { width: 100, height: 40 }, {
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: scopes,
      // A terminal that shows OSC 9;4 progress (`terminal_progress.supportedFor`).
      WT_SESSION: "fx-permissions-busy",
    }, true);
    let filler: ReturnType<typeof Bun.spawn> | undefined;
    try {
      await session.sendText("Create small.txt");
      await waitForFileApproval(session);
      let resumedAt = 0;
      const { atStop } = await stopBusyReader(serverPid, () => readFileSync(tracePath, "utf8"), scopes);
      const owedBefore = atStop.split("progress owed bytes=").length;
      try {
        // Fills what the terminal can hold; the write waits for the reader.
        filler = Bun.spawn(["sh", "-c", `head -c 1048576 /dev/zero | tr '\\0' ' ' > ${shellQuote(paneTty)}`], { stdout: "ignore", stderr: "ignore" });
        await waitForTrace(tracePath, (trace) => trace.split("progress owed bytes=").length > owedBefore, "a progress report the stopped terminal could not take", TIMEOUT);
        // Only the bytes already in the terminal's buffer go out before fx's.
        filler.kill();
        await filler.exited;
      } finally {
        // Read before the terminal reads again, so the drain it starts is
        // never left out.
        resumedAt = readFileSync(tracePath, "utf8").length;
        process.kill(serverPid, "SIGCONT");
      }
      await waitForTrace(tracePath, (trace) => trace.slice(resumedAt).includes("owed bytes drained"), "the owed bytes to go out with no frame", 5_000);
      await session.sendKeys("1");
      await session.waitForText("SMALL_WRITE_DONE", TIMEOUT);
      expectCleanStderr(stderrPath);
    } finally {
      filler?.kill();
      await session.kill();
      activeSession = null;
    }
  }, TIMEOUT * 4);
});

describe.skipIf(!tmuxAvailable())("TUI terminal writes on a busy terminal", () => {
  test("a terminal title that comes while the terminal is stopped waits in order and goes out whole once it reads", async () => {
    // The terminal's reader stops while a turn runs, and its buffer is filled
    // from outside until fx's frames meet WouldBlock. Only then does the
    // session title arrive, so fx owes the title (OSC 0) to the busy
    // terminal: it must wait behind what fx already owed, go out whole once
    // the terminal reads again, and show as the pane's title.
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    const tapePath = join(root.root, "tape.fxtape");
    writeFileSync(tracePath, "");
    const title = "Busy Title 7q";
    let releaseTitle!: () => void;
    const titleHeld = new Promise<void>((resolve) => { releaseTitle = resolve; });
    let releaseTurn!: () => void;
    const turnHeld = new Promise<void>((resolve) => { releaseTurn = resolve; });
    let turnRequests = 0;
    // The title model answers only once the terminal is full; the turn's
    // reply waits until the title has shown.
    const model = "openai/gpt-5.5";
    const gateway = startDynamicFakeGateway(async () => {
      turnRequests++;
      await turnHeld;
      return finalText("BUSY_TITLE_DONE");
    }, {
      models: [{ id: model, type: "language", tags: ["tool-use"] }],
      titleResponses: [async () => {
        await titleHeld;
        return finalText(title);
      }],
    });
    gateways.push(gateway);
    const scopes = "terminal,frame_commit";
    const { session, stderrPath, serverPid, paneTty } = await launchOwnServer(root, gateway, { width: 100, height: 30 }, {
      FX_MODEL: model,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: scopes,
      FX_RECORD: tapePath,
    }, true);
    let filler: ReturnType<typeof Bun.spawn> | undefined;
    try {
      await session.sendText("Name this session.");
      await session.waitForPane(() => turnRequests >= 1, TIMEOUT);
      // Read before the stop: nothing may run between the stop's trace and
      // the stop itself.
      const tapeAtStop = readTapeFrames(tapePath, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).length;
      const { stoppedAt } = await stopBusyReader(serverPid, () => readFileSync(tracePath, "utf8"), scopes);
      let titleOwed = "";
      try {
        filler = Bun.spawn(["sh", "-c", `head -c 1048576 /dev/zero | tr '\\0' ' ' > ${shellQuote(paneTty)}`], { stdout: "ignore", stderr: "ignore" });
        await waitForTrace(tracePath, (trace) => trace.slice(stoppedAt).includes("WouldBlock"), "a frame the full terminal refused");
        releaseTitle();
        await waitForTrace(tracePath, (trace) => trace.slice(stoppedAt).includes("title owed bytes="), "the title the full terminal could not take");
        titleOwed = readFileSync(tracePath, "utf8").slice(stoppedAt).split("\n").find((row) => row.includes("title owed bytes="))!;
        filler.kill();
        await filler.exited;
      } finally {
        releaseTitle();
        process.kill(serverPid, "SIGCONT");
      }
      const owedLine = /title owed bytes=(\d+) owed_total=(\d+) .*owed_titles=(\d+)/.exec(titleOwed);
      expect(owedLine).not.toBeNull();
      // The title waits whole, behind whatever was owed before it.
      expect(Number(owedLine![2])).toBeGreaterThanOrEqual(Number(owedLine![1]));
      expect(Number(owedLine![3])).toBe(1);
      await waitForTrace(tracePath, (trace) => trace.slice(stoppedAt).includes("owed bytes drained"), "the owed bytes going out once the terminal reads");
      const titleShown = async () => (await session.paneTitle()).includes(title);
      const deadline = Date.now() + TIMEOUT;
      while (!(await titleShown()) && Date.now() < deadline) await Bun.sleep(25);
      expect(await session.paneTitle()).toContain(title);
      releaseTurn();
      await session.waitForReplyAndTurnEnd("BUSY_TITLE_DONE", TIMEOUT);

      // On the wire after the stop, the title's sequence is whole and sent
      // once, and nothing fx wrote cuts into it.
      const wire = readTapeFrames(tapePath, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).slice(tapeAtStop).map((frame) => frame.payload.toString("latin1")).join("");
      const sequence = `\x1b]0;${title}\x1b\\`;
      expect(wire.split(sequence).length - 1).toBe(1);
      expect(readFileSync(tracePath, "utf8")).not.toContain("title dropped");
      expectCleanStderr(stderrPath);
    } finally {
      releaseTitle();
      releaseTurn();
      filler?.kill();
      await session.kill();
      activeSession = null;
    }
  }, TIMEOUT * 4);
});

// A check of the leave's own write alone would fail an update the terminal
// took in two writes, and would not find a leave that two writes split.
describe("expectAtomicApprovalExit over the joined writes", () => {
  const restore = "\x1b[?1000l\x1b[?1006l\x1b[?1049l\x1b[?25l";
  const exit = `\x1b[?2026h\x1b[?25l${restore}\x1b[0m\x1b[2J\x1b[3J\x1b[Hrows\x1b[?2026l\x1b[?25h`;
  let dir: string | null = null;
  afterEach(() => {
    if (dir) rmSync(dir, { recursive: true, force: true });
    dir = null;
  });
  const tapeOf = (payloads: string[]): string => {
    dir ??= mkdtempSync(join(tmpdir(), "fx-approval-exit-joined-"));
    const path = join(dir, `tape-${payloads.join("").length}-${payloads[0]!.length}.fxtape`);
    writeFileSync(path, tapeBytes(payloads.map((payload) => ({ kind: 1, payload }))));
    return path;
  };

  test("an exit the terminal took in two writes still reads as one update", async () => {
    for (let cut = 1; cut < exit.length; cut += 1) {
      await expectAtomicApprovalExit(tapeOf([exit.slice(0, cut), exit.slice(cut)]), 0);
    }
  });

  test("a leave outside the update that holds the restore still fails", async () => {
    const paint = "\x1b[?2026h\x1b[?25lrows\x1b[?2026l";
    await expect(expectAtomicApprovalExit(tapeOf([paint, restore, paint]), 0)).rejects.toThrow();
    await expect(expectAtomicApprovalExit(tapeOf([restore, paint]), 0)).rejects.toThrow();
  });

  test("a screen reset after the update ends fails, in the same write or a later one", async () => {
    const reset = "\x1b[0m\x1b[2J\x1b[3J\x1b[H";
    const update = `\x1b[?2026h\x1b[?25l${restore}rows\x1b[?2026l`;
    const late = `${update}${reset}\x1b[?25h`;
    await expect(expectAtomicApprovalExit(tapeOf([late]), 0)).rejects.toThrow();
    for (let cut = 1; cut < late.length; cut += 1) {
      await expect(expectAtomicApprovalExit(tapeOf([late.slice(0, cut), late.slice(cut)]), 0)).rejects.toThrow();
    }
    // A reset in a later update is that update's own.
    await expectAtomicApprovalExit(tapeOf([update, `\x1b[?2026h${reset}more\x1b[?2026l`]), 0);
  });
});

test("fullDisplayClearCount counts a screen clear that two writes split once", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-clear-count-joined-"));
  try {
    const text = "a\x1b[2Jb\x1b[2Jc";
    for (let cut = 1; cut < text.length; cut += 1) {
      const tapePath = join(dir, `cut-${cut}.fxtape`);
      writeFileSync(tapePath, tapeBytes([{ kind: 1, payload: text.slice(0, cut) }, { kind: 1, payload: text.slice(cut) }]));
      expect({ cut, clears: await fullDisplayClearCount(tapePath) }).toEqual({ cut, clears: 2 });
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

// Bytes that wait in the cooked tty while fx is stopped
// at an approval read as type-ahead when `fg` resumes it. fx drops every
// escape sequence there whole (`src/ui/terminal/cooked_typeahead.zig`), so
// no digit of a terminal reply answers the approval: not of a private CSI
// past the key decoder's 32-byte discard bound, and not of an OSC 11 with no
// color.
test.skipIf(!tmuxAvailable())(
  "terminal replies queued while fx is stopped at an approval answer nothing when fg resumes it",
  async () => {
    const root = createIsolatedRoot();
    const tracePath = join(root.root, "trace.log");
    const stderrPath = join(root.root, "stderr.log");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([
      shellRunTurn("approve_me", "printf ok > approved.txt"),
      replyTurn("after_deny", "DENIED_TURN_END"),
    ]);
    const session = await TmuxSession.create({
      cmd: "/bin/sh -i",
      cwd: root.workspace,
      isolated: true,
      width: 120,
      height: 40,
      env: { ...gatewayEnv(root, gateway, { FX_SOUND: "0", FX_TRACE_LOG: tracePath }), PS1: "SHELL> " },
    });
    activeSession = session;
    await session.waitForText("SHELL>", TIMEOUT);
    await session.sendText(`${shellQuote(FX_BIN)} 2>${shellQuote(stderrPath)}`);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run the command.");
    await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
    await session.sendKeys("C-z");
    await session.waitForPane((pane) => /stopped|suspended/i.test(pane), TIMEOUT);
    // One line runs `fg`; the shell reads only that line of the cooked
    // tty, so the next one waits there for fx: two replies whose last
    // bytes are digits, and an Enter.
    const replies = "\x1b[?1111111111111111111111111111111111111111n\x1b]11;1\x07";
    await session.sendHexBytes([...Buffer.from(`fg\r${replies}\r`)].map((byte) => byte.toString(16).padStart(2, "0")));
    await waitForTrace(tracePath, (trace) => trace.includes("event=job_control_resume_redraw"), "the resume");
    await waitForTrace(tracePath, (trace) => trace.includes("event=typeahead_sequences"), "the replies read as type-ahead");
    await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
    expect(readFileSync(tracePath, "utf8")).toContain("event=typeahead_sequences_dropped count=2");
    expect(existsSync(join(root.workspace, "approved.txt"))).toBe(false);
    expect(gateway.requests).toHaveLength(1);
    // The approval still waits for the person, who denies it.
    await session.sendKeys("3");
    await session.waitForText("DENIED_TURN_END", TIMEOUT);
    expect(existsSync(join(root.workspace, "approved.txt"))).toBe(false);
    expectCleanStderr(stderrPath);
  },
  TIMEOUT * 3,
);

// A file approval asked while the pane is below the file review screen's
// minimum height cannot show the path or diff, so no yes key may answer it
// until a frame shows it.
describe.skipIf(!tmuxAvailable())("tui: unseen file approval", () => {
  for (const key of ["Enter", "1"] as const) {
    test(`a file approval asked while the pane is too small takes no ${key}, then answers once it shows`, async () => {
      const root = createIsolatedRoot();
      const target = join(root.workspace, "unseen.txt");
      const tracePath = join(root.root, "trace.log");
      let release!: () => void;
      let requested!: () => void;
      const released = new Promise<void>((resolve) => (release = resolve));
      const wasRequested = new Promise<void>((resolve) => (requested = resolve));
      const gateway = startFakeGateway([
        async () => {
          requested();
          await released;
          return toolCall("unseen_write", "write_file", { path: "unseen.txt", content: "written after it showed\n" });
        },
        finalText("unseen file approval handled"),
      ]);
      const { session } = await launch(root, gateway, {}, {
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "input,permission,resize",
      });
      const traceHas = (needle: string) => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes(needle);
      const waitTrace = async (needle: string) => {
        const deadline = Date.now() + TIMEOUT;
        while (!traceHas(needle)) {
          if (Date.now() > deadline) throw new Error(`timed out waiting for ${needle}`);
          await new Promise((resolve) => setTimeout(resolve, 50));
        }
      };
      await session.sendText("Create the unseen fixture.");
      await wasRequested;
      await session.resizeWindow(120, 4, 0);
      await waitTrace("[resize] settled_reset_committed");
      release();
      await waitTrace("event=permission_requested");
      expect((await session.capturePaneGrid()).join("\n")).not.toContain(APPLY_QUESTION);

      if (key === "Enter") await session.sendKeys("Enter");
      else await session.sendLiteralText(key);
      await waitTrace("approval_answer_blocked");
      expect(readFileSync(tracePath, "utf8")).toContain("reason=not_shown");
      expect(existsSync(target)).toBe(false);
      expect(traceHas("event=permission_decision")).toBe(false);

      const beforeGrow = readFileSync(tracePath, "utf8").length;
      await session.resizeWindow(120, 40, 0);
      const growDeadline = Date.now() + TIMEOUT;
      while (!readFileSync(tracePath, "utf8").slice(beforeGrow).includes("[resize] settled_reset_committed")) {
        if (Date.now() > growDeadline) throw new Error("timed out waiting for settled resize at 120x40");
        await new Promise((resolve) => setTimeout(resolve, 25));
      }
      await waitForFileApproval(session, { required: ["unseen.txt"] });
      expect(existsSync(target)).toBe(false);
      await decide(session, 1);
      await session.waitForText("unseen file approval handled", TIMEOUT);
      expect(readFileSync(target, "utf8")).toBe("written after it showed\n");
    }, TIMEOUT * 3);
  }
});
