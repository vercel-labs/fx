// Opening a saved session from the session picker (`fx -r`, `/resume`) runs
// off the UI thread: the selected row shows it opening, a second Enter opens
// nothing extra, Esc drops the open and keeps the picker, and other keys
// stay responsive (`tests/tla/session_picker/SessionOpen.tla`). The open
// is held with FX_TEST_SESSION_OPEN_HELD and FX_TEST_SESSION_OPEN_RELEASE
// (`src/core/session/session_open_test_controls.zig`), once the session is open
// and its writer lock is taken, and its finalize with
// FX_TEST_SESSION_FINALIZE_HELD and FX_TEST_SESSION_FINALIZE_RELEASE.
import { expect, test } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv } from "../evals/eval-helpers";
import { startFakeIssuer, unauthorized, writeFxLogin } from "./fx-login-fakes";
import { bunSpawnFx } from "./fx-spawn";
import { waitForCondition, waitForPath, withoutEscapes as stripAnsi } from "./fixtures/shared-helpers";
import { readWholeStdoutFrames } from "./render-lab/tape";
import { largeSessionQuestion, saveLargeSession } from "./large-session";
import { copyV1Fixture, rootSessionIds } from "./saved-sessions";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeShellRun,
  hasEmptyComposer,
  isComposerLine,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  tmuxRawPasteFlags,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
// `tests/fixtures/v1-sessions` "plain": the second is the newer, so it lists
// first and is selected when the picker opens.
const NEWER = "CONV_FIRST 2";
const OLDER = "CONV_FIRST 1";
const OPENING = "Opening…";
// fx's loading marker, the `•` of `• Working`, blinks before the label.
const MARKER_ON = "• Opening…";

function rowOf(pane: string, title: string): string {
  return stripAnsi(pane).split("\n").find((line) => line.includes(title)) ?? "";
}

// FXC-4324: this reader left all but the ESC of an escape it did not read
// whole, such as ESC 7, ESC ( B, or a CSI with an intermediate byte.
test("rowOf leaves no byte of ESC 7, ESC ( B, or a CSI with an intermediate byte", () => {
  expect(rowOf(`pa01\x1b7pa02\x1b(Bpa03\x1b[2 qpa04 ${NEWER}\n${OLDER}`, NEWER)).toBe(`pa01pa02pa03pa04 ${NEWER}`);
});

async function waitForTrace(tracePath: string, text: string, timeout = TIMEOUT): Promise<string> {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    if (trace.includes(text)) return trace;
    await Bun.sleep(10);
  }
  throw new Error(`Timed out waiting for trace text ${text}`);
}

/// The terminal turns light, as a real one reports it: tmux answers fx's
/// background query from the pane's style, after the theme notification.
function turnTerminalLight(session: TmuxSession): void {
  session.run(["set-option", "-p", "-t", session.name, "window-style", "bg=#ffffff"]);
  const buffer = `${session.name}-theme-light`;
  session.run(["load-buffer", "-b", buffer, "-"], { input: Buffer.from("\x1b[?997;2n"), stdio: ["pipe", "pipe", "pipe"] });
  session.run(["paste-buffer", ...tmuxRawPasteFlags(), "-d", "-b", buffer, "-t", session.name]);
}

function setup() {
  // macOS temp folders are links (/var to /private/var); fx keys sessions by the resolved workspace.
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-resume-open-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(workspace, { recursive: true });
  mkdirSync(home, { recursive: true });
  const v1Ids = copyV1Fixture(home, "plain", 2, workspace);
  const held = join(root, "held");
  const release = join(root, "release");
  const stderrPath = join(root, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = join(root, "trace.log");
  const gateway = startFakeGateway([]);
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-resume-open-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_TEST_SESSION_OPEN_HELD: held,
    FX_TEST_SESSION_OPEN_RELEASE: release,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "frame_commit,session",
  };
  return { root, home, workspace, v1Ids, held, release, stderrPath, tracePath, gateway, env };
}

async function openPicker(fixture: ReturnType<typeof setup>): Promise<TmuxSession> {
  const active = await TmuxSession.create({
    cmd: `"${FX_BIN}" -r`,
    cwd: fixture.workspace,
    env: fixture.env,
    stderrPath: fixture.stderrPath,
    width: 100,
    height: 30,
  });
  await active.waitForPane((pane) => pane.includes("Sessions 2") && pane.includes(NEWER) && pane.includes(OLDER), TIMEOUT);
  return active;
}

function framesWritten(tracePath: string): number {
  if (!existsSync(tracePath)) return 0;
  return readFileSync(tracePath, "utf8").split("\n").filter((line) => line.includes("[frame_commit] wire_frame")).length;
}

async function waitForFrameAfter(tracePath: string, seen: number, timeout = TIMEOUT): Promise<void> {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (framesWritten(tracePath) > seen) return;
    await Bun.sleep(10);
  }
  throw new Error(`no frame after the ${seen} written`);
}

/// The frames fx writes over one second once nothing on screen changes: none,
/// since the opening row's marker stopped with its open.
async function framesWhileIdle(tracePath: string): Promise<number> {
  // The screen's last change, such as the switch's second frame, lands first.
  const settleBy = Date.now() + TIMEOUT;
  let seen = framesWritten(tracePath);
  let quietSince = Date.now();
  while (Date.now() - quietSince < 500 && Date.now() < settleBy) {
    await Bun.sleep(50);
    const now = framesWritten(tracePath);
    if (now !== seen) {
      seen = now;
      quietSince = Date.now();
    }
  }
  // An observation window, not a wait for state: no signal marks "no frame".
  await Bun.sleep(1_000);
  return framesWritten(tracePath) - seen;
}

async function waitForResumed(active: TmuxSession, title: string): Promise<string> {
  return active.waitForPane((pane) => {
    const text = stripAnsi(pane);
    return !text.includes("enter resume") && text.includes(title) && hasEmptyComposer(text);
  }, TIMEOUT);
}

test.skipIf(!tmuxAvailable())(
  "Enter on a slow session shows Opening… on its row, a second Enter opens nothing extra, and keys stay responsive",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      // The worker holds the session open; the UI thread is free.
      await waitForPath(`${fixture.held}.1`, TIMEOUT, 10);
      const opening = await active.waitForPane((pane) => rowOf(pane, NEWER).includes(MARKER_ON), TIMEOUT);
      expect(rowOf(opening, OLDER)).not.toContain("Opening");
      expect(rowOf(opening, OLDER)).toMatch(/\bturns?\b/);
      // The marker blinks: its off half leaves the label where it was.
      const dark = await active.waitForPane((pane) => {
        const row = rowOf(pane, NEWER);
        return row.includes(OPENING) && !row.includes("•");
      }, TIMEOUT);
      expect(rowOf(dark, NEWER).indexOf(OPENING)).toBe(rowOf(opening, NEWER).indexOf(OPENING));
      // The blink is frames: they keep coming while the row opens, though
      // nothing else on screen changes.
      const blinking = framesWritten(fixture.tracePath);
      await waitForFrameAfter(fixture.tracePath, blinking);

      await active.sendKeys("Enter");
      // Keys still reach the picker: the search filters the rows at once,
      // and the opening row keeps its mark when it shows again.
      // The search also matches workspace path words, which the temp folder's
      // random name fills, so it types what only the older title holds.
      const search = "FIRST 1";
      await active.sendLiteral(search);
      await active.waitForPane((pane) => rowOf(pane, OLDER).length > 0 && rowOf(pane, NEWER).length === 0, TIMEOUT);
      for (let typed = 0; typed < search.length; typed++) await active.sendKeys("BSpace");
      await active.waitForPane((pane) => rowOf(pane, OLDER).length > 0 && rowOf(pane, NEWER).includes(OPENING), TIMEOUT);

      writeFileSync(fixture.release, "");
      await waitForResumed(active, NEWER);
      expect(await framesWhileIdle(fixture.tracePath)).toBe(0);
      // The second Enter started no second open.
      expect(existsSync(`${fixture.held}.2`)).toBe(false);
      expect(rootSessionIds(fixture.home)).toHaveLength(1);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

function hexBytes(text: string): string[] {
  return [...Buffer.from(text, "latin1")].map((byte) => byte.toString(16).padStart(2, "0"));
}

// The deep review of #6851 (0a, 5c): the picker installs the session it
// opened from the loop's tick, with no wait for a paste that is open, and the
// switch reset the paste. The rest of it then arrived as keys, and its
// carriage return sent the prompt in the resumed session.
test.skipIf(!tmuxAvailable())(
  "a bracketed paste open when the picker installs the session it opened is dropped up to its end marker, so none of it is typed or sent",
  async () => {
    const fixture = setup();
    fixture.env.FX_TRACE_SCOPES = "frame_commit,session,input";
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      await waitForPath(`${fixture.held}.1`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);

      // The paste opens while the session opens, and its rest comes after
      // the install.
      await active.sendHexBytes(hexBytes("\x1b[200~hello"));
      await waitForTrace(fixture.tracePath, "paste begin owner=");
      writeFileSync(fixture.release, "");
      await waitForTrace(fixture.tracePath, "event=picker_open_installed");
      await waitForResumed(active, NEWER);
      await active.sendHexBytes(hexBytes("world\r\x1b[201~"));
      // Keys after the end marker are the person's again.
      await active.sendLiteral("zq9");
      const typed = await active.waitForPane((pane) => composerContains(pane, "zq9"), TIMEOUT);

      expect(fixture.gateway.requestCount()).toBe(0);
      expect(stripAnsi(typed)).not.toContain("world");
      expect(stripAnsi(typed)).not.toContain("hello");
      // The person is told its rest was dropped (R3.8).
      expect(stripAnsi(typed)).toContain("Input that arrived right after the paste was ignored.");

      await active.sendKeys("C-u");
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "Esc while a session opens drops the open and keeps the picker, which then opens it again",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      await waitForPath(`${fixture.held}.1`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);

      await active.sendKeys("Escape");
      const kept = await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes("enter resume") && !text.includes("Opening") && rowOf(pane, NEWER).length > 0;
      }, TIMEOUT);
      expect(rowOf(kept, NEWER)).toMatch(/\bturns?\b/);
      expect(await framesWhileIdle(fixture.tracePath)).toBe(0);

      // The dropped open let the session's writer lock go: a new open
      // takes it and reaches the hold again.
      await active.sendKeys("Enter");
      await waitForPath(`${fixture.held}.2`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);
      writeFileSync(`${fixture.release}.2`, "");
      await waitForResumed(active, NEWER);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a converting open says what it left out in the session it opens, never in the open one, even after Esc",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // A conversion leaves out a file that is not a file or folder, and
      // says so (D56, D62).
      for (const id of fixture.v1Ids) {
        const terminal = join(fixture.home, ".fx", "sessions", id, "terminal");
        mkdirSync(terminal, { recursive: true });
        symlinkSync("/etc/hosts", join(terminal, "badlink"));
      }
      const leftOut = "converted without terminal/badlink";
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      await waitForPath(`${fixture.held}.1`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes("enter resume") && !text.includes("Opening");
      }, TIMEOUT);
      // The worker converted the session; the open one shows nothing of it.
      expect(stripAnsi(await active.captureFullScrollback())).not.toContain(leftOut);

      await active.sendKeys("Down");
      await active.sendKeys("Enter");
      await waitForPath(`${fixture.held}.2`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, OLDER).includes(OPENING), TIMEOUT);
      writeFileSync(`${fixture.release}.2`, "");
      await waitForResumed(active, OLDER);
      const opened = await active.waitForPane((pane) => stripAnsi(pane).includes(leftOut), TIMEOUT);
      expect(stripAnsi(opened).split(leftOut)).toHaveLength(2);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a theme change while the open finalizes waits for the install",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // The read runs through; the worker's finalize of the replayed
      // transcript, which reads the theme, is held.
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      const finalizeRelease = join(fixture.root, "finalize-release");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "frame_commit,session,theme",
      });
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      await waitForPath(`${finalizeHeld}.1`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);

      turnTerminalLight(active);
      const held = await waitForTrace(fixture.tracePath, "theme_update_held reason=session_picker_open");
      expect(held).not.toContain("theme_update_settled");

      writeFileSync(finalizeRelease, "");
      await waitForResumed(active, NEWER);
      const settled = await waitForTrace(fixture.tracePath, "theme_update_settled light=true");
      expect(settled.indexOf("event=picker_open_installed")).toBeGreaterThanOrEqual(0);
      expect(settled.indexOf("event=picker_open_installed")).toBeLessThan(settled.indexOf("theme_update_settled"));

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "an open abandoned on a hidden instance lets a theme change on the shown one apply once its finalize ends",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      const finalizeRelease = join(fixture.root, "finalize-release");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "frame_commit,session,theme",
      });
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --instances 2`,
        cwd: fixture.workspace,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 100,
        height: 30,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("/resume");
      await active.waitForPane((pane) => pane.includes(NEWER) && pane.includes(OLDER), TIMEOUT);
      await active.sendKeys("Enter");
      await waitForPath(`${finalizeHeld}.1`, TIMEOUT, 10);
      // Esc gives the open up while its worker finalizes; a finalize does
      // not stop midway, so the worker runs on.
      await active.sendKeys("Escape");
      await waitForTrace(fixture.tracePath, "event=picker_open_cancelled reason=escape stage=finalize");
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume") && !stripAnsi(pane).includes(OPENING), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => !stripAnsi(pane).includes("enter resume"), TIMEOUT);

      // Instance 2 shows; the first one, never polled while hidden, keeps
      // the abandoned open.
      await active.sendHexBytes(["18"]);
      await active.waitForPane((pane) => pane.includes("Agents 2"), TIMEOUT);
      await active.sendKeys("Down");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);

      writeFileSync(finalizeRelease, "");
      turnTerminalLight(active);
      const settled = await waitForTrace(fixture.tracePath, "theme_update_settled light=true");
      // No poll of the hidden instance freed the open first.
      expect(settled).not.toContain("event=picker_open_dropped");
      // The redraw in the new theme still shows instance 2.
      await active.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl+X while a row opens closes the picker, so a theme change on the instance it shows applies",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      const finalizeRelease = join(fixture.root, "finalize-release");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "frame_commit,session,theme",
      });
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --instances 2`,
        cwd: fixture.workspace,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 100,
        height: 30,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("/resume");
      await active.waitForPane((pane) => pane.includes(NEWER) && pane.includes(OLDER), TIMEOUT);
      await active.sendKeys("Enter");
      await waitForPath(`${finalizeHeld}.1`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);

      // No Esc: the agents list opens over the picker, which closes and
      // drops the open, as two Esc presses do.
      await active.sendHexBytes(["18"]);
      await active.waitForPane((pane) => pane.includes("Agents 2") && !stripAnsi(pane).includes("enter resume"), TIMEOUT);
      await waitForTrace(fixture.tracePath, "event=picker_open_cancelled reason=picker_closed stage=finalize");
      await active.sendKeys("Down");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);

      writeFileSync(finalizeRelease, "");
      turnTerminalLight(active);
      const settled = await waitForTrace(fixture.tracePath, "theme_update_settled light=true");
      // No poll of the hidden instance freed the open first.
      expect(settled).not.toContain("event=picker_open_dropped");
      await active.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

/// The gateway refuses a request, as it does a team without a gateway tool:
/// the subagent waits on a card the person answers.
function refused(): Response {
  return new Response(
    JSON.stringify({
      error: { type: "invalid_request_error", message: "Gateway-executed tool(s) are not available for this team: gateway.exa_search." },
    }),
    { status: 400, headers: { "content-type": "application/json" } },
  );
}

/// The digit of the card's choice named `label`.
function cardDigit(pane: string, label: string): string {
  const row = stripAnsi(pane).split("\n").find((line) => line.includes(label));
  const digit = row ? /([1-9])/.exec(row) : null;
  if (!digit) throw new Error(`no choice "${label}" in:\n${pane}`);
  return digit[1]!;
}

type WaitCardRun = {
  active: TmuxSession;
  fixture: ReturnType<typeof setup>;
  finalizeRelease: string;
};

/// Main starts subagent "payer", whose first request waits until a row of
/// `/resume` opens on main and its finalize is held. The answer `childAnswer`
/// gives makes payer wait for the person: its card is lent to main's screen,
/// over the picker. `choice` names the card's choice to press, if any, and
/// `answer` checks what follows.
async function withWaitCardOverOpeningRow(
  childAnswer: () => Response,
  choice: string | null,
  answer: (run: WaitCardRun) => Promise<void>,
  prepare: (home: string) => Record<string, string | undefined> = () => ({}),
  query = "",
): Promise<void> {
  const fixture = setup();
  fixture.gateway.stop();
  let releaseChild!: () => void;
  const childWaits = new Promise<void>((resolve) => {
    releaseChild = resolve;
  });
  let childRequests = 0;
  const gateway = startDynamicFakeGateway(async (body) => {
    if (!body.includes("WAIT_CARD_MAIN")) {
      childRequests += 1;
      if (childRequests > 1) return fakeGatewayFinalText("WAIT_CARD_CHILD_DONE");
      await childWaits;
      return childAnswer();
    }
    if (body.includes('"call_wait_card"')) return fakeGatewayFinalText("WAIT_CARD_MAIN_DONE");
    return fakeGatewaySse([
      {
        type: "tool-call",
        toolCallId: "call_wait_card",
        toolName: "subagent",
        input: { request: { action: "message", agent: "payer", message: "WAIT_CARD_CHILD" } },
      },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
  });
  let active: TmuxSession | null = null;
  let passed = false;
  try {
    writeFileSync(fixture.release, "");
    const finalizeHeld = join(fixture.root, "finalize-held");
    const finalizeRelease = join(fixture.root, "finalize-release");
    Object.assign(fixture.env, {
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
      FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
      FX_TRACE_SCOPES: "frame_commit,session,theme,host,input",
      ...prepare(fixture.home),
    });
    active = await TmuxSession.create({
      cmd: FX_BIN,
      cwd: fixture.workspace,
      env: fixture.env,
      stderrPath: fixture.stderrPath,
      width: 110,
      height: 32,
    });
    await active.waitForComposer(TIMEOUT);
    await active.sendText("WAIT_CARD_MAIN");
    await active.waitForText("WAIT_CARD_MAIN_DONE", TIMEOUT);
    await active.sendText("/resume");
    await active.waitForPane((pane) => pane.includes(NEWER) && pane.includes(OLDER), TIMEOUT);
    if (query) {
      await active.sendLiteral(query);
      await active.waitForPane((pane) => pane.includes(NEWER) && !pane.includes(OLDER), TIMEOUT);
    }
    await active.sendKeys("Enter");
    await waitForPath(`${finalizeHeld}.1`, TIMEOUT, 10);
    // The search box holds the query too, so look for the row itself.
    await active.waitForPane((pane) => stripAnsi(pane).split("\n").some((line) => line.includes(NEWER) && line.includes(OPENING)), TIMEOUT);

    releaseChild();
    await waitForTrace(fixture.tracePath, "wait_card_lent");
    if (choice !== null) {
      const card = await active.waitForPane((pane) => stripAnsi(pane).includes(choice), TIMEOUT);
      await active.sendKeys(cardDigit(card, choice));
    }
    await answer({ active, fixture, finalizeRelease });
    expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
    passed = true;
  } finally {
    releaseChild();
    if (active) await active.kill();
    gateway.stop();
    if (passed) rmSync(fixture.root, { recursive: true, force: true });
    else console.error(`retained resume-open artifacts at ${fixture.root}`);
  }
}

test.skipIf(!tmuxAvailable())(
  "opening a subagent's screen from its wait card while a row opens closes the picker, so a theme change applies",
  async () => {
    await withWaitCardOverOpeningRow(refused, "Open payer's screen", async ({ active, fixture, finalizeRelease }) => {
      await waitForTrace(fixture.tracePath, "agent_switched");
      // Leaving main closes its picker and drops the open, as Ctrl+X does,
      // and the search typed in it never becomes main's draft (R3.8).
      await waitForTrace(fixture.tracePath, "event=picker_open_cancelled reason=picker_closed stage=finalize");
      await waitForTrace(fixture.tracePath, `menu closed and its query cleared reason=agent_switched menu=sessions query_bytes=${NEWER.length}`);

      writeFileSync(finalizeRelease, "");
      turnTerminalLight(active);
      const settled = await waitForTrace(fixture.tracePath, "theme_update_settled light=true");
      // No poll of hidden main freed the open first.
      expect(settled).not.toContain("event=picker_open_dropped");
    }, undefined, NEWER);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a subagent's sign-in wait while a row opens closes the picker its sign-in opens over",
  async () => {
    const issuer = startFakeIssuer({ refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }) });
    try {
      // The wait opens the sign-in on the instance on screen by itself, as
      // the card's Sign in does.
      await withWaitCardOverOpeningRow(
        unauthorized,
        null,
        async ({ active, fixture }) => {
          await waitForTrace(fixture.tracePath, "event=picker_open_cancelled reason=picker_closed stage=finalize");
          await active.waitForPane((pane) => !stripAnsi(pane).includes("enter resume"), TIMEOUT);
        },
        (home) => {
          writeFxLogin(home, issuer.issuerUrl, "seeded-token");
          return {
            AI_GATEWAY_API_KEY: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          };
        },
      );
    } finally {
      issuer.stop();
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "fx --resume of a v1 session shows a left-out file name's escape bytes as text",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      const name = "bad\x1b[31m\x1b]999;owned\x07link";
      const terminal = join(fixture.home, ".fx", "sessions", fixture.v1Ids[1]!, "terminal");
      mkdirSync(terminal, { recursive: true });
      symlinkSync("/etc/hosts", join(terminal, name));
      const tapePath = join(fixture.root, "resume.fxtape");
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --resume ${fixture.v1Ids[1]}`,
        cwd: fixture.workspace,
        env: { ...fixture.env, FX_TEST_SESSION_OPEN_HELD: undefined, FX_TEST_SESSION_OPEN_RELEASE: undefined, FX_RECORD: tapePath },
        stderrPath: fixture.stderrPath,
        width: 100,
        height: 30,
      });
      await active.waitForPane((pane) => stripAnsi(pane).includes("converted without terminal/bad\\x1b[31m\\x1b]999;owned\\x07link"), TIMEOUT);
      const wire = Buffer.concat((await readWholeStdoutFrames(tapePath, TIMEOUT)).map((frame) => frame.payload)).toString();
      expect(wire).toContain("converted without terminal/bad\\x1b[31m");
      expect(wire).not.toContain("bad\x1b[31m");
      expect(wire).not.toContain("\x1b]999;owned");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "quitting while a session opens exits at once and leaves the session to open again",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      await waitForPath(`${fixture.held}.1`, TIMEOUT, 10);
      await active.waitForPane((pane) => rowOf(pane, NEWER).includes(OPENING), TIMEOUT);
      // The open holds the session's lock; Ctrl+C twice still exits at once.
      await active.sendKeys("C-c");
      await active.waitForPane((pane) => pane.includes("press ctrl+c again to exit"), TIMEOUT);
      const quitAt = Date.now();
      await active.sendKeys("C-c");
      expect(await active.waitForSessionEnd(10_000)).toBe(true);
      expect(Date.now() - quitAt).toBeLessThan(5_000);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");

      // Nothing of the dropped open holds the session: the next fx opens it.
      rmSync(`${fixture.held}.1`, { force: true });
      writeFileSync(fixture.release, "");
      active = await openPicker(fixture);
      await active.sendKeys("Enter");
      await waitForResumed(active, NEWER);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

/// A session saved by `fx ask` in `first`, and the picker opened in `other`
/// (D112). A prompt that holds FOLDER_PWD runs `pwd` in the shell, and one
/// that holds FOLDER_TOUCH writes a file, which ask mode asks about.
async function setupTwoFolders(reply?: (body: string) => Response | Promise<Response> | undefined) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-resume-folder-")));
  const home = join(root, "home");
  const first = join(root, "projA");
  const other = join(root, "projB");
  for (const folder of [home, first, other]) mkdirSync(folder, { recursive: true });
  const stderrPath = join(root, "stderr.log");
  writeFileSync(stderrPath, "");
  const gateway = startDynamicFakeGateway((body) => {
    const own = reply?.(body);
    if (own) return own;
    if (body.includes("FOLDER_TOUCH")) {
      return body.includes("touch_1") ? fakeGatewayFinalText("TOUCH_DONE") : fakeShellRun("touch_1", "touch folder-ask-marker.txt");
    }
    if (!body.includes("FOLDER_PWD")) return fakeGatewayFinalText("FOLDER_STARTED");
    return body.includes("pwd_1") ? fakeGatewayFinalText("PWD_DONE") : fakeShellRun("pwd_1", "pwd");
  });
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-resume-folder-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
  };
  const created = bunSpawnFx(["ask", "--json", "FOLDER_START"], {
    cwd: first,
    env: fxChildEnv(env),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr] = await Promise.all([new Response(created.stdout).text(), new Response(created.stderr).text()]);
  expect(await created.exited, stderr).toBe(0);
  const id: string = JSON.parse(stdout).session_id;
  return { root, home, first, other, stderrPath, gateway, env, id };
}

/// The folder each saved session works in, as `fx sessions --all --json` lists it.
async function sessionFolders(fixture: Awaited<ReturnType<typeof setupTwoFolders>>): Promise<string[][]> {
  const listed = bunSpawnFx(["sessions", "--all", "--json"], {
    cwd: fixture.other,
    env: fxChildEnv(fixture.env),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const stdout = await new Response(listed.stdout).text();
  expect(await listed.exited).toBe(0);
  return (JSON.parse(stdout).sessions as Array<{ id: string; workspace_root: string }>).map((session) => [session.id, session.workspace_root]);
}

/// `fx -r` in the other folder, with `flags` before it, and the picker on
/// every folder's sessions with the session's row selected.
async function openPickerOnAllFolders(fixture: Awaited<ReturnType<typeof setupTwoFolders>>, flags = ""): Promise<TmuxSession> {
  const active = await TmuxSession.create({
    cmd: `"${FX_BIN}"${flags ? ` ${flags}` : ""} -r`,
    cwd: fixture.other,
    env: fixture.env,
    stderrPath: fixture.stderrPath,
    width: folderQuestionPaneWidth(fixture.first),
    height: 30,
  });
  await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
  await active.sendKeys("Tab");
  await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_START"), TIMEOUT);
  return active;
}

const folderQuestion = (folder: string) => `This session works in ${folder}. Restart fx there?`;

/// A pane wide enough for the whole folder question about `folder`. The
/// picker cuts that row to the pane less its two-column indent, and a long
/// temp folder, or one of wide characters, makes it wider than 200 columns,
/// so the width counts terminal columns, not UTF-16 code units.
function folderQuestionPaneWidth(folder: string): number {
  return Math.max(200, Bun.stringWidth(folderQuestion(folder)) + 8);
}

/// Whether `line` shows in the pane's text, also where fx wrapped it onto
/// more rows: the folder lines wrap where the paths are long, as macOS's temp
/// folders are. A row break may stand for a space or fall inside a word;
/// every other character must match.
function includesAcrossRows(text: string, line: string): boolean {
  const rowBreak = " *\\n +";
  const pattern = [...line]
    .map((char) => (char === " " ? `(?: |${rowBreak})` : `${char.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?:${rowBreak})?`))
    .join("");
  return new RegExp(pattern).test(text);
}

test.skipIf(!tmuxAvailable())(
  "a session from another folder asks where to work, and n opens it here with the line that says it moved (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await openPickerOnAllFolders(fixture);
      await active.sendKeys("Enter");
      const asked = await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      expect(stripAnsi(asked)).toContain("enter restart there     n open here     esc back");
      // Nothing moved the session while the person chooses.
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.first]]);

      await active.sendLiteral("n");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return includesAcrossRows(text, `this session worked in ${fixture.first} · it now works in ${fixture.other}`) && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.other]]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "while the folder question shows, an edit or a paste leaves the search and its list as they were, so the answer acts on the row shown (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // A second session, in this folder, that the search hides.
      const saved = bunSpawnFx(["ask", "--json", "OTHER_ROW_START"], {
        cwd: fixture.other,
        env: fxChildEnv(fixture.env),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });
      const savedErr = await new Response(saved.stderr).text();
      expect(await saved.exited, savedErr).toBe(0);
      const otherId: string = JSON.parse(await new Response(saved.stdout).text()).session_id;

      active = await openPickerOnAllFolders(fixture);
      await active.waitForPane((pane) => stripAnsi(pane).includes("OTHER_ROW_START"), TIMEOUT);
      const search = "FOLDER_START";
      await active.sendLiteral(search);
      await active.waitForPane((pane) => !stripAnsi(pane).includes("OTHER_ROW_START"), TIMEOUT);
      // The cursor sits inside the search, so Delete has text to take too.
      for (let step = 0; step < 3; step++) await active.sendKeys("Left");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);

      // Ctrl+U, Ctrl+W, Ctrl+H, Delete, Alt+Backspace, and a paste.
      for (const key of ["C-u", "C-w", "C-h", "DC", "M-BSpace"]) await active.sendKeys(key);
      await active.pasteText("zzzz_nomatch");
      // Esc goes back to the list once every key before it was read.
      await active.sendKeys("Escape");
      const back = await active.waitForPane((pane) => !stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      expect(composerContains(stripAnsi(back), search)).toBe(true);
      expect(stripAnsi(back)).toContain("FOLDER_START");
      expect(stripAnsi(back)).not.toContain("OTHER_ROW_START");
      expect(stripAnsi(back)).not.toContain("zzzz_nomatch");

      // An arrow goes back to the list too, as Esc does, and keeps the search.
      for (const key of ["Down", "Up"]) {
        await active.sendKeys("Enter");
        await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
        await active.sendKeys(key);
        const listed = await active.waitForPane((pane) => {
          const text = stripAnsi(pane);
          return !text.includes(folderQuestion(fixture.first)) && text.includes("enter resume");
        }, TIMEOUT);
        expect(composerContains(stripAnsi(listed), search)).toBe(true);
      }

      // The same row asks again, and its answer opens that session.
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendLiteral("n");
      await active.waitForPane(
        (pane) => includesAcrossRows(stripAnsi(pane), `this session worked in ${fixture.first} · it now works in ${fixture.other}`),
        TIMEOUT,
      );
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect((await sessionFolders(fixture)).sort()).toEqual([[fixture.id, fixture.other], [otherId, fixture.other]].sort());
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "the folder restart keeps the launch's --ask, so a write still asks though full access is set (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // FX_PERMISSION_MODE gives full access; the launch flag narrows it to ask.
      active = await openPickerOnAllFolders(fixture, "--ask");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("FOLDER_STARTED") && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("FOLDER_TOUCH");
      await active.waitForText("Would you like to run the following command?", TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      const touchRequest = fixture.gateway.requests.find((request) => request.body.includes("FOLDER_TOUCH"));
      expect(touchRequest?.body).toContain("Runtime context: permission mode is ask.");
      expect(touchRequest?.body).toContain(`workspace_root: ${fixture.first}`);
      // 3 refuses the command, and the turn ends without it.
      await active.sendKeys("3");
      await active.waitForPane((pane) => stripAnsi(pane).includes("TOUCH_DONE") && hasEmptyComposer(stripAnsi(pane)), TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a full-access profile narrowed to ask stays in ask across the folder restart, so a write still asks (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    const profileDir = join(fixture.home, ".fx", "agents", "wide");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Full access", permission_mode: "full-access" }));
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --profile wide`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: folderQuestionPaneWidth(fixture.first),
        height: 30,
      });
      await active.waitForPane((pane) => hasEmptyComposer(stripAnsi(pane)) && stripAnsi(pane).includes("full access"), TIMEOUT);
      await active.sendText("/permissions ask");
      await active.waitForPane((pane) => stripAnsi(pane).includes("ask · "), TIMEOUT);
      await active.sendText("/resume");
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_START"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("FOLDER_STARTED") && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("FOLDER_TOUCH");
      await active.waitForText("Would you like to run the following command?", TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      // 3 refuses the command, and the turn ends without it.
      await active.sendKeys("3");
      await active.waitForPane((pane) => stripAnsi(pane).includes("TOUCH_DONE") && hasEmptyComposer(stripAnsi(pane)), TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "the folder restart names no mode the person did not choose, so a session's ask profile still asks (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    const profileDir = join(fixture.home, ".fx", "agents", "careful");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Asks first", permission_mode: "ask" }));
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // A session that ran in the ask profile, in the session's folder.
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --profile careful`,
        cwd: fixture.first,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
      });
      await active.waitForPane((pane) => hasEmptyComposer(stripAnsi(pane)) && stripAnsi(pane).includes("ask · "), TIMEOUT);
      await active.sendText("CAREFUL_START");
      await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_STARTED") && hasEmptyComposer(stripAnsi(pane)), TIMEOUT);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;

      // fx -r in the other folder starts in full access (FX_PERMISSION_MODE),
      // and the person chooses no mode before the restart.
      active = await openPickerOnAllFolders(fixture);
      await active.waitForPane((pane) => stripAnsi(pane).includes("CAREFUL_START"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("CAREFUL_START") && text.includes("FOLDER_STARTED") && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("FOLDER_TOUCH");
      await active.waitForText("Would you like to run the following command?", TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      await active.sendKeys("3");
      await active.waitForPane((pane) => stripAnsi(pane).includes("TOUCH_DONE") && hasEmptyComposer(stripAnsi(pane)), TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a session the startup picker opens gets its ask profile back before its interrupted request goes on, so a write still asks",
  async () => {
    // The first request of CAREFUL_WORK waits forever; once released, the
    // model asks to write a file.
    let holding = true;
    const fixture = await setupTwoFolders((body) => {
      if (!body.includes("CAREFUL_WORK")) return undefined;
      if (body.includes("touch_1")) return fakeGatewayFinalText("TOUCH_DONE");
      if (holding) return new Promise<Response>(() => {});
      return fakeShellRun("touch_1", "touch folder-ask-marker.txt");
    });
    const profileDir = join(fixture.home, ".fx", "agents", "careful");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Asks first", permission_mode: "ask" }));
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --profile careful`,
        cwd: fixture.first,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
      });
      await active.waitForPane((pane) => hasEmptyComposer(stripAnsi(pane)) && stripAnsi(pane).includes("ask · "), TIMEOUT);
      await active.sendText("CAREFUL_WORK");
      expect(await waitForCondition(() => fixture.gateway.requests.some((request) => request.body.includes("CAREFUL_WORK")), TIMEOUT)).toBe(true);
      // The window closes mid-turn, so the turn stays open for the next launch.
      await active.kill();
      active = null;
      holding = false;

      // Many unreadable host records make the group's restore slow, so a
      // request queued before it would run its tool call first.
      const hosts = join(fixture.home, ".fx", "hosts");
      mkdirSync(hosts, { recursive: true });
      const junk = "x".repeat(2048);
      for (let index = 0; index < 20_000; index++) writeFileSync(join(hosts, `junk${index}.json`), junk);

      // fx -r in the same folder starts in full access (FX_PERMISSION_MODE).
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" -r`,
        cwd: fixture.first,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
      });
      // The interrupted session has no title yet; it lists first, as the newest.
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume") && stripAnsi(pane).includes("Untitled session"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForText("Would you like to run the following command?", TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      await active.sendKeys("3");
      await active.waitForPane((pane) => stripAnsi(pane).includes("TOUCH_DONE") && hasEmptyComposer(stripAnsi(pane)), TIMEOUT);
      expect(existsSync(join(fixture.first, "folder-ask-marker.txt"))).toBe(false);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "Esc on the folder question goes back to the list, and Enter on it restarts fx in the session's folder (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await openPickerOnAllFolders(fixture);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("enter resume") && text.includes("FOLDER_START");
      }, TIMEOUT);
      // Tab changes the scope, which goes back to the list too.
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("[Current workspace]");
      }, TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => stripAnsi(pane).includes("[All workspaces]") && stripAnsi(pane).includes("FOLDER_START"), TIMEOUT);

      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      // fx starts again in the session's folder, and the session opens there unmoved.
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("FOLDER_STARTED") && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes("PWD_DONE"), TIMEOUT);
      const afterShell = fixture.gateway.requests.find((request) => request.body.includes("FOLDER_PWD") && request.body.includes("pwd_1"));
      expect(afterShell?.body).toContain(fixture.first);
      expect(afterShell?.body).not.toContain(fixture.other);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.first]]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

type TwoFolders = Awaited<ReturnType<typeof setupTwoFolders>>;

/// Another session, saved by `fx ask` in `folder`: a second picker row.
async function saveSessionIn(fixture: TwoFolders, folder: string, prompt: string): Promise<string> {
  const created = bunSpawnFx(["ask", "--json", prompt], {
    cwd: folder,
    env: fxChildEnv(fixture.env),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr] = await Promise.all([new Response(created.stdout).text(), new Response(created.stderr).text()]);
  expect(await created.exited, stderr).toBe(0);
  return JSON.parse(stdout).session_id;
}

/// `fx --resume <id>` in the other folder, with `prompt` as its first prompt when given.
async function launchResumeInOther(fixture: TwoFolders, prompt?: string): Promise<TmuxSession> {
  return TmuxSession.create({
    cmd: `"${FX_BIN}" --resume ${fixture.id}${prompt ? ` ${prompt}` : ""}`,
    cwd: fixture.other,
    env: fixture.env,
    stderrPath: fixture.stderrPath,
    width: folderQuestionPaneWidth(fixture.first),
    height: 30,
  });
}

function folderOf(folders: string[][], id: string): string | undefined {
  return new Map(folders.map(([session, folder]) => [session!, folder!])).get(id);
}

/// The requests that carry FOLDER_PWD: the prompt's, then the one with `pwd`'s result.
/// The composer's own line: the lowest line on screen that starts like one.
function lastComposerLine(pane: string): string | undefined {
  return pane.split("\n").filter(isComposerLine).at(-1);
}

function pwdRequests(fixture: TwoFolders): Array<{ body: string }> {
  return fixture.gateway.requests.filter((request) => request.body.includes("FOLDER_PWD"));
}

/// The folder `pwd` printed, from the request that carries its result.
function pwdFolder(fixture: TwoFolders): string {
  const request = pwdRequests(fixture).find((candidate) => candidate.body.includes("pwd_1"));
  if (!request) throw new Error("no request carries pwd's result");
  for (const message of JSON.parse(request.body).prompt as Array<{ content: unknown }>) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<{ type?: string; toolCallId?: string; output?: { value: string } }>) {
      if (part.type === "tool-result" && part.toolCallId === "pwd_1") return JSON.parse(part.output!.value).output_delta.trim();
    }
  }
  throw new Error("the request holds no pwd result");
}

const movedLine = (fixture: TwoFolders) => `this session worked in ${fixture.first} · it now works in ${fixture.other}`;

test.skipIf(!tmuxAvailable())(
  "fx --resume <id> in another folder asks on the session's row, and n opens it here with the line that says it moved (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // A newer session of this folder lists first, so the launch selects the session's own row.
      const newer = await saveSessionIn(fixture, fixture.other, "OTHER_START");
      active = await launchResumeInOther(fixture);
      const asked = await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      expect(stripAnsi(asked)).toContain("enter restart there     n open here     esc back");
      expect(stripAnsi(asked)).toContain("OTHER_START");
      // Nothing moved the session while the person chooses.
      expect(folderOf(await sessionFolders(fixture), fixture.id)).toBe(fixture.first);

      await active.sendLiteral("n");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return includesAcrossRows(text, movedLine(fixture)) && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      const folders = await sessionFolders(fixture);
      expect(folderOf(folders, fixture.id)).toBe(fixture.other);
      expect(folderOf(folders, newer)).toBe(fixture.other);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "fx --resume <id> in another folder restarts fx in the session's folder on Enter (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await launchResumeInOther(fixture);
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("FOLDER_STARTED") && hasEmptyComposer(text);
      }, TIMEOUT);
      await active.sendText("FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes("PWD_DONE"), TIMEOUT);
      const afterShell = pwdRequests(fixture).find((request) => request.body.includes("pwd_1"));
      expect(afterShell?.body).toContain(fixture.first);
      expect(afterShell?.body).not.toContain(fixture.other);
      expect(pwdFolder(fixture)).toBe(fixture.first);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.first]]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "fx --resume <id> of a session whose folder is gone opens here at once and says so (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      rmSync(fixture.first, { recursive: true, force: true });
      active = await launchResumeInOther(fixture);
      const opened = await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return includesAcrossRows(text, `${fixture.first} no longer exists · this session now works in ${fixture.other}`) && hasEmptyComposer(text);
      }, TIMEOUT);
      expect(stripAnsi(opened)).toContain("FOLDER_STARTED");
      expect(stripAnsi(opened)).not.toContain("Restart fx there?");
      expect(stripAnsi(opened)).not.toContain("enter resume");
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.other]]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a launch prompt waits for the folder question, and n sends it in the session opened here (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await launchResumeInOther(fixture, "FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);

      await active.sendLiteral("n");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return includesAcrossRows(text, movedLine(fixture)) && text.includes("PWD_DONE") && hasEmptyComposer(text);
      }, TIMEOUT);
      const afterShell = pwdRequests(fixture).find((request) => request.body.includes("pwd_1"));
      // The prompt went into the resumed session, and `pwd` ran here.
      expect(afterShell?.body).toContain("FOLDER_START");
      expect(pwdFolder(fixture)).toBe(fixture.other);
      expect(pwdRequests(fixture)).toHaveLength(2);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.other]]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a launch prompt goes only to the launch's session: another session opened after Esc gets it in its composer, unsent (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      await saveSessionIn(fixture, fixture.other, "OTHER_START");
      active = await launchResumeInOther(fixture, "FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("enter resume") && text.includes("OTHER_START");
      }, TIMEOUT);
      // The newer session lists first, above the launch's.
      await active.sendKeys("Up");
      await active.sendKeys("Enter");
      // The composer is the lowest composer line on screen; a sent prompt
      // shows above it in the transcript, with the composer empty below.
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes("session resumed: OTHER_START") && (lastComposerLine(text) ?? "").includes("FOLDER_PWD");
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a restart into another session than the launch's sends no launch prompt and prints it so it is not lost (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    const third = join(fixture.root, "projC");
    mkdirSync(third, { recursive: true });
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      await saveSessionIn(fixture, third, "THIRD_START");
      active = await launchResumeInOther(fixture, "FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("enter resume") && text.includes("THIRD_START");
      }, TIMEOUT);
      await active.sendKeys("Up");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(third)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(third)) && text.includes("session resumed: THIRD_START") && hasEmptyComposer(text);
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toContain("fx: the first prompt of the launch was for another session, so it was not sent:\nFOLDER_PWD\n");
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(pwdRequests(fixture)).toHaveLength(0);
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a launch prompt waits through Esc, and the restart in the session's folder sends it there (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await launchResumeInOther(fixture, "FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("enter resume") && text.includes("FOLDER_START");
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);

      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("PWD_DONE") && hasEmptyComposer(text);
      }, TIMEOUT);
      const afterShell = pwdRequests(fixture).find((request) => request.body.includes("pwd_1"));
      expect(afterShell?.body).toContain("FOLDER_START");
      expect(afterShell?.body).not.toContain(fixture.other);
      expect(pwdFolder(fixture)).toBe(fixture.first);
      expect(pwdRequests(fixture)).toHaveLength(2);
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(await sessionFolders(fixture)).toEqual([[fixture.id, fixture.first]]);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a prompt given to a bare fx --resume waits for the picker and goes to the composer of the session it opens, unsent (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      await saveSessionIn(fixture, fixture.other, "OTHER_START");
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --resume -- FOLDER_PWD`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
      });
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes("enter resume") && text.includes("OTHER_START");
      }, TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes("session resumed: OTHER_START") && (lastComposerLine(text) ?? "").includes("FOLDER_PWD");
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a waiting launch prompt stays out of another menu's search, and goes to the composer, unsent, when that menu closes (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --instances 2 --resume -- FOLDER_PWD`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
      });
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
      // Ctrl+X closes the picker and opens the agent list, whose search is the composer.
      await active.sendKeys("C-x");
      const listed = await active.waitForPane((pane) => stripAnsi(pane).includes("enter switch"), TIMEOUT);
      expect(stripAnsi(listed)).not.toContain("FOLDER_PWD");
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes("enter switch") && (lastComposerLine(text) ?? "").includes("FOLDER_PWD");
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "closing the first instance while its launch prompt waits says on the instance that takes over that it was not sent (R3.8)",
  async () => {
    const fixture = await setupTwoFolders();
    const tracePath = join(fixture.root, "trace.log");
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --instances 2 --resume -- FOLDER_PWD`,
        cwd: fixture.other,
        env: { ...fixture.env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input" },
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
      });
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
      // The agent list holds the composer, so the launch prompt waits; Delete twice closes the first instance.
      await active.sendKeys("C-x");
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter switch"), TIMEOUT);
      await active.sendKeys("BSpace");
      await active.waitForPane((pane) => stripAnsi(pane).includes("press delete again to close this instance"), TIMEOUT);
      await active.sendKeys("BSpace");
      await active.waitForPane((pane) => stripAnsi(pane).includes("the first prompt of the launch was not sent: its instance was closed"), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes("esc back") && !text.includes("enter switch") && hasEmptyComposer(text);
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(tracePath, "utf8")).toContain("event=launch_prompt_dropped reason=first_instance_closed prompt_bytes=10");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a restart from a bare fx --resume sends no launch prompt and prints it with the words that the launch named no session (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --resume -- FOLDER_PWD`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: folderQuestionPaneWidth(fixture.first),
        height: 30,
      });
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_START"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("session resumed: FOLDER_START") && hasEmptyComposer(text);
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toContain("fx: the launch named no session, so its first prompt was not sent:\nFOLDER_PWD\n");
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(pwdRequests(fixture)).toHaveLength(0);
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a launch prompt that meets text typed before fx started is not sent, and a notice says so (R3.8)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // fx starts only once the keys are in the terminal, so the composer
      // holds them when the launch prompt would be sent. The shell waits for
      // the gate file the test writes after typing, and gives up after 10 s.
      const gate = join(fixture.root, "start-fx");
      const waitForGate = `n=0; until [ -e ${shellQuote(gate)} ]; do n=$((n+1)); if [ "$n" -gt 200 ]; then echo "the gate never opened" >&2; exit 3; fi; sleep 0.05; done`;
      active = await TmuxSession.create({
        cmd: `sh -c ${shellQuote(`${waitForGate}; exec ${shellQuote(FX_BIN)} FOLDER_PWD`)}`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 200,
        height: 30,
        startupWaitMs: 0,
      });
      await active.sendLiteral("TYPED_EARLY");
      writeFileSync(gate, "");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return (
          text.includes("the first prompt of the launch was not sent: the composer held text") &&
          (lastComposerLine(text) ?? "").includes("TYPED_EARLY")
        );
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

/// A plain `fx FOLDER_PWD` in the other folder that reads `keys` before its
/// first frame: they reach the terminal before fx starts, and the shell starts
/// fx only once the test wrote the gate file after typing them. With
/// `rawEnter`, the terminal passes Enter on as `\r`, as it does for a key
/// typed after fx set the terminal up and before its first frame. The keys
/// then wait until `stty -icrnl` has run: a key that came before it would be
/// cooked into `\n`, and on macOS the shell often starts that late.
async function launchWithEarlyKeys(fixture: TwoFolders, keys: string, options: { rawEnter?: boolean } = {}): Promise<TmuxSession> {
  const gate = join(fixture.root, "start-fx");
  const waitForGate = `n=0; until [ -e ${shellQuote(gate)} ]; do n=$((n+1)); if [ "$n" -gt 200 ]; then echo "the gate never opened" >&2; exit 3; fi; sleep 0.05; done`;
  const rawEnterSet = join(fixture.root, "raw-enter-set");
  const rawEnter = options.rawEnter ? `stty -icrnl && : > ${shellQuote(rawEnterSet)}; ` : "";
  const active = await TmuxSession.create({
    cmd: `sh -c ${shellQuote(`${rawEnter}${waitForGate}; exec ${shellQuote(FX_BIN)} FOLDER_PWD`)}`,
    cwd: fixture.other,
    env: fixture.env,
    stderrPath: fixture.stderrPath,
    width: folderQuestionPaneWidth(fixture.first),
    height: 30,
    startupWaitMs: 0,
  });
  if (options.rawEnter) await waitForPath(rawEnterSet, TIMEOUT, 10);
  await active.sendLiteral(keys);
  writeFileSync(gate, "");
  return active;
}

/// A plain launch whose session picker opens before its first frame, from a
/// Super+R typed early. A terminal sends that key's sequence only once fx set
/// it up, and fx reads keys queued in a cooked tty as pasted text
/// (vercel-labs/fx/153), so the key goes in as `rawEnter` keys do.
async function launchWithEarlyPicker(fixture: TwoFolders): Promise<TmuxSession> {
  const active = await launchWithEarlyKeys(fixture, "\x1b[114;9u", { rawEnter: true });
  await active.waitForPane((pane) => {
    const text = stripAnsi(pane);
    return text.includes("enter resume") && text.includes("FOLDER_START") && text.includes("OTHER_START");
  }, TIMEOUT);
  return active;
}

test.skipIf(!tmuxAvailable())(
  "a plain launch prompt that waits behind a picker opened before the first frame goes to the composer of the session picked, unsent (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      await saveSessionIn(fixture, fixture.other, "OTHER_START");
      active = await launchWithEarlyPicker(fixture);
      // The newest session, this folder's, lists first.
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes("session resumed: OTHER_START") && (lastComposerLine(text) ?? "").includes("FOLDER_PWD");
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a plain launch prompt that waits behind an early picker is printed, not sent, when the restart opens another folder's session (D112, R3.8)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      await saveSessionIn(fixture, fixture.other, "OTHER_START");
      active = await launchWithEarlyPicker(fixture);
      await active.sendKeys("Down");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(folderQuestion(fixture.first)) && text.includes("session resumed: FOLDER_START") && hasEmptyComposer(text);
      }, TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toContain("fx: the first prompt of the launch was for another session, so it was not sent:\nFOLDER_PWD\n");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a plain launch prompt that waits behind an early picker is sent in the launch's own session when the picker closes without an open (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      await saveSessionIn(fixture, fixture.other, "OTHER_START");
      active = await launchWithEarlyPicker(fixture);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => stripAnsi(pane).includes("PWD_DONE"), TIMEOUT);
      expect(pwdFolder(fixture)).toBe(fixture.other);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a plain launch prompt waits, unsent, in the composer of the session a /new before the first frame opens (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await launchWithEarlyKeys(fixture, "/new\r", { rawEnter: true });
      await active.waitForPane((pane) => (lastComposerLine(stripAnsi(pane)) ?? "").includes("FOLDER_PWD"), TIMEOUT);
      expect(pwdRequests(fixture)).toHaveLength(0);
      // A /new that had not run would hold the composer, and the prompt would not be in it.
      expect(stripAnsi(await active.capturePane())).not.toContain("composer held text");
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes("PWD_DONE"), TIMEOUT);
      expect(pwdFolder(fixture)).toBe(fixture.other);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

const HELD_TEXT_NOTICE = "the first prompt of the launch was not sent: the composer held text";

/// The user text of the last request the fake Gateway received.
function lastUserText(fixture: TwoFolders): string {
  const body = fixture.gateway.requests.at(-1)?.body ?? "";
  const messages = (JSON.parse(body) as { prompt: Array<{ role: string; content: string | Array<{ type: string; text?: string }> }> }).prompt;
  const content = messages.filter((message) => message.role === "user").at(-1)?.content ?? "";
  return typeof content === "string" ? content : content.map((part) => part.text ?? "").join("");
}

// A default tty is cooked: before fx sets raw mode it turns every typed or
// pasted carriage return into a line feed, so fx cannot tell an Enter from a
// line break in pasted text. The queued bytes reach the composer as one paste
// and nothing is sent until a fresh Enter (vercel-labs/fx/153,
// `src/ui/terminal/cooked_typeahead.zig`).
test.skipIf(!tmuxAvailable())(
  "a /new and Enter typed in the cooked tty before fx sets raw mode wait unsent in the composer, and a fresh Enter runs /new (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    const requestsBefore = fixture.gateway.requests.length;
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await launchWithEarlyKeys(fixture, "/new\r");
      const held = await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes(HELD_TEXT_NOTICE) && lastComposerLine(text) === "┃ /new";
      }, TIMEOUT);
      expect(stripAnsi(held)).not.toContain("Unknown command");
      expect(fixture.gateway.requests).toHaveLength(requestsBefore);
      await active.sendKeys("Enter");
      // /new opens a fresh session: the notice of the launch's own session goes.
      const fresh = await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return !text.includes(HELD_TEXT_NOTICE) && hasEmptyComposer(text);
      }, TIMEOUT);
      expect(stripAnsi(fresh)).not.toContain("Unknown command");
      expect(fixture.gateway.requests).toHaveLength(requestsBefore);
      expect(pwdRequests(fixture)).toHaveLength(0);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

for (const [keys, composerLines, sent] of [
  ["hello\r/new\r", ["hello", "/new"], "hello\n/new"],
  ["x\r", ["x"], "x"],
] as const) {
  test.skipIf(!tmuxAvailable())(
    `lines typed or pasted in the cooked tty before fx sets raw mode wait unsent in the composer as text, and a fresh Enter sends them: ${JSON.stringify(keys)} (vercel-labs/fx/153)`,
    async () => {
      const fixture = await setupTwoFolders();
      const requestsBefore = fixture.gateway.requests.length;
      let active: TmuxSession | null = null;
      let passed = false;
      try {
        active = await launchWithEarlyKeys(fixture, keys);
        const composer = composerLines.map((line) => `┃ ${line}`).join("\n");
        const held = await active.waitForPane((pane) => {
          const text = stripAnsi(pane);
          return text.includes(HELD_TEXT_NOTICE) && text.includes(composer);
        }, TIMEOUT);
        // No line of it was sent or run, and the composer has no empty last line.
        expect(fixture.gateway.requests).toHaveLength(requestsBefore);
        expect(stripAnsi(held)).not.toContain("Unknown command");
        expect(stripAnsi(held)).not.toContain(`${composer}\n┃`);
        await active.sendKeys("Enter");
        await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_STARTED"), TIMEOUT);
        expect(fixture.gateway.requests).toHaveLength(requestsBefore + 1);
        expect(lastUserText(fixture)).toBe(sent);
        expect(pwdRequests(fixture)).toHaveLength(0);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        passed = true;
      } finally {
        if (active) await active.kill();
        fixture.gateway.stop();
        if (passed) rmSync(fixture.root, { recursive: true, force: true });
        else console.error(`retained resume-folder artifacts at ${fixture.root}`);
      }
    },
    TIMEOUT * 3,
  );
}

// Terminal replies that came before fx set raw mode wait in the cooked tty
// with the text typed then, such as a color-scheme report a terminal sends
// on its own. fx sends each of its own queries after raw mode turns on, so it
// drops every escape sequence there whole (`src/ui/terminal/cooked_typeahead.zig`),
// and the composer holds only the typed text.
const EARLY_REPLIES = [
  "\x1b[?997;1n", // color-scheme report
  "\x1b[?62;22;52c", // primary device attributes
  "\x1b[>1;10;0c", // secondary device attributes
  "\x1b]11;rgb:0000/0000/0000\x1b\\", // OSC 11 background
  "\x1b[?2026;2$y", // DECRPM
  "\x1b[?5522;0$y", // clipboard mode report
  "\x1b[?31u", // kitty keyboard flags
  "\x1b[?12;40;1R", // DEC cursor position report
].join("");

test.skipIf(!tmuxAvailable())(
  "terminal replies typed in the cooked tty before fx sets raw mode never reach the composer, and only the typed text waits there (vercel-labs/fx/153)",
  async () => {
    const fixture = await setupTwoFolders();
    const tracePath = join(fixture.root, "trace.log");
    const requestsBefore = fixture.gateway.requests.length;
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      active = await launchWithEarlyKeys({ ...fixture, env: { ...fixture.env, FX_TRACE_LOG: tracePath } }, `${EARLY_REPLIES}hi\r`);
      // The pane also shows the cooked tty's echo of the bytes, from before
      // fx started; the composer holds only the typed text.
      await active.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return text.includes(HELD_TEXT_NOTICE) && lastComposerLine(text) === "┃ hi";
      }, TIMEOUT);
      await waitForTrace(tracePath, "event=typeahead_sequences_dropped count=8");
      expect(fixture.gateway.requests).toHaveLength(requestsBefore);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_STARTED"), TIMEOUT);
      expect(lastUserText(fixture)).toBe("hi");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a folder restart after an update replaced the running fx on disk starts the installed fx in the session's folder (D112)",
  async () => {
    const fixture = await setupTwoFolders();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      const installDir = join(fixture.root, "install");
      mkdirSync(installDir);
      const installedFx = join(installDir, "fx");
      copyFileSync(FX_BIN, installedFx);
      chmodSync(installedFx, 0o755);
      active = await TmuxSession.create({
        cmd: `${shellQuote(installedFx)} -r`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: folderQuestionPaneWidth(fixture.first),
        height: 30,
      });
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_START"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      // An update writes the new fx beside the old one and renames it over it
      // (`upgrade_helpers.replaceBinary`), so the file this fx runs from is gone.
      const staged = join(installDir, "fx.new");
      copyFileSync(FX_BIN, staged);
      chmodSync(staged, 0o755);
      renameSync(staged, installedFx);

      await active.sendKeys("Enter");
      // A restart that cannot start says so on stderr, and the pane's fx ends.
      const restarting = active;
      await restarting.waitForPane((pane) => {
        const text = stripAnsi(pane);
        return (!text.includes(folderQuestion(fixture.first)) && text.includes("FOLDER_STARTED") && hasEmptyComposer(text)) || !restarting.isAlive();
      }, TIMEOUT);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      await active.sendText("FOLDER_PWD");
      await active.waitForPane((pane) => stripAnsi(pane).includes("PWD_DONE"), TIMEOUT);
      expect(pwdFolder(fixture)).toBe(fixture.first);
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

/// Bytes in one `ulimit -f` block of `/bin/sh`: bash, which is `/bin/sh` on
/// macOS, counts 1024; dash on Linux counts 512. Measured as
/// `sessions.test.ts` measures it.
function shLimitBlockBytes(): number {
  const probe = join(tmpdir(), `fx-resume-ulimit-${process.pid}`);
  Bun.spawnSync(["/bin/sh", "-c", `trap '' XFSZ; ulimit -f 1; head -c 4096 /dev/zero > ${shellQuote(probe)}`]);
  const bytes = statSync(probe).size;
  rmSync(probe, { force: true });
  return bytes;
}

test.skipIf(!tmuxAvailable())(
  "a folder restart that a failed save stops says so, and how to resume the session from its folder, and harms no saved session (R3.8, D112)",
  async () => {
    // The file-size limit, in bytes on every shell: many times what fx writes
    // before the reply, where each line repeats the workspace path, so a long
    // temp folder still fits. The reply alone is longer, so its save cannot fit.
    const limitBytes = 64 * 1024;
    const bigReply = `BIG_REPLY_DONE ${"x".repeat(limitBytes)}`;
    const fixture = await setupTwoFolders((body) =>
      body.includes("BIG_REPLY_PLEASE") && !body.includes("AFTER_THE_SKIP") ? fakeGatewayFinalText(bigReply) : undefined,
    );
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      // The limit, with SIGXFSZ ignored, makes the save fail with
      // `error.FileTooBig` instead of ending fx.
      const limitBlocks = Math.floor(limitBytes / shLimitBlockBytes());
      active = await TmuxSession.create({
        cmd: `/bin/sh -c ${shellQuote(`trap "" XFSZ; ulimit -f ${limitBlocks}; exec ${shellQuote(FX_BIN)}`)}`,
        cwd: fixture.other,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: folderQuestionPaneWidth(fixture.first),
        height: 30,
        remainOnExit: true,
      });
      await active.waitForPane((pane) => hasEmptyComposer(stripAnsi(pane)), TIMEOUT);
      await active.sendText("BIG_REPLY_PLEASE");
      await active.waitForPane((pane) => stripAnsi(pane).includes("Couldn't save this turn: a file-size limit was reached"), TIMEOUT);
      await active.sendText("/resume");
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), TIMEOUT);
      await active.sendKeys("Tab");
      await active.waitForPane((pane) => stripAnsi(pane).includes("FOLDER_START"), TIMEOUT);
      await active.sendKeys("Enter");
      await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
      await active.sendKeys("Enter");
      // The pane's wrapper records fx's exit status as fx exits; tmux can
      // mark the pane dead many seconds later.
      const ended = active;
      await ended.waitForPane(() => ended.recordedExitStatus() !== null, TIMEOUT);
      expect(ended.recordedExitStatus()).toBe(1);
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe(
        "fx: couldn't save the session: a file-size limit was reached\n" +
          `fx: couldn't start again in ${fixture.first}: session not saved\nResume the session from that folder with:\nfx --resume ${fixture.id}\n`,
      );
      await active.kill();
      active = null;

      // No saved session is harmed: the one the restart was for stays in its
      // folder, the one whose save failed stays in this one, and each resumes.
      const folders = await sessionFolders(fixture);
      expect(folders).toHaveLength(2);
      expect(folders).toContainEqual([fixture.id, fixture.first]);
      const unsaved = folders.find(([, folder]) => folder === fixture.other);
      expect(unsaved).toBeDefined();
      for (const [id, folder] of [
        [fixture.id, fixture.first],
        [unsaved![0], fixture.other],
      ]) {
        const resumed = bunSpawnFx(["ask", "--json", "--resume", id, `AFTER_THE_SKIP ${id}`], {
          cwd: folder,
          env: fxChildEnv(fixture.env),
          stdin: "ignore",
          stdout: "pipe",
          stderr: "pipe",
        });
        const [resumedOut, resumedErr] = await Promise.all([new Response(resumed.stdout).text(), new Response(resumed.stderr).text()]);
        expect(await resumed.exited, resumedErr).toBe(0);
        expect(JSON.parse(resumedOut).session_id).toBe(id);
      }
      const afterSkip = fixture.gateway.requests.find((request) => request.body.includes(`AFTER_THE_SKIP ${fixture.id}`));
      expect(afterSkip?.body).toContain("FOLDER_START");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-folder artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

// The shutdown hold keeps the exit past its deadline, so the closer cuts it
// (`tests/tla/tui_close/TuiRelaunch.tla` RelaunchOnce, FailureReported).
for (const mode of ["restarts", "missing executable"] as const) {
  test.skipIf(!tmuxAvailable())(
    `a folder restart that the shutdown deadline cuts still runs, with its launch prompt: ${mode} (D112)`,
    async () => {
      const fixture = await setupTwoFolders();
      const held = join(fixture.root, "held");
      const release = join(fixture.root, "release");
      const trace = join(fixture.root, "trace");
      const exe = join(fixture.root, "bin", "fx");
      let active: TmuxSession | null = null;
      let passed = false;
      try {
        mkdirSync(join(fixture.root, "bin"));
        copyFileSync(FX_BIN, exe);
        chmodSync(exe, 0o755);
        active = await TmuxSession.create({
          cmd: `${shellQuote(exe)} --resume ${fixture.id} FOLDER_PWD`,
          cwd: fixture.other,
          env: {
            ...fixture.env,
            FX_TEST_SHUTDOWN_RELEASE_HELD: held,
            FX_TEST_SHUTDOWN_RELEASE_RELEASE: release,
            FX_TRACE_LOG: trace,
            FX_TRACE_SCOPES: "app,shutdown,session,upgrade",
          },
          stderrPath: fixture.stderrPath,
          width: folderQuestionPaneWidth(fixture.first),
          height: 30,
          remainOnExit: true,
        });
        await active.waitForPane((pane) => stripAnsi(pane).includes(folderQuestion(fixture.first)), TIMEOUT);
        // The running fx keeps its file open; the restart finds none at its path.
        if (mode === "missing executable") rmSync(exe);
        await active.sendKeys("Enter");
        await waitForPath(held, TIMEOUT, 25);
        const pane = active;
        if (mode === "missing executable") {
          await pane.waitForPane(() => pane.recordedExitStatus() !== null, TIMEOUT);
          expect(readFileSync(trace, "utf8")).toContain("event=exit_cut reason=deadline");
          expect(pane.recordedExitStatus()).toBe(1);
          expect(readFileSync(fixture.stderrPath, "utf8")).toBe(
            `fx: couldn't start again in ${fixture.first}: shutdown timed out\nResume the session from that folder with:\nfx --resume ${fixture.id}\n` +
              "The launch's first prompt was not sent.\n",
          );
          expect(await pane.captureFullScrollback()).not.toContain("Resume this session with:");
          passed = true;
          return;
        }
        // The restarted fx sends the launch prompt in the session's folder.
        await pane.waitForPane((text) => stripAnsi(text).includes("PWD_DONE") && hasEmptyComposer(stripAnsi(text)), TIMEOUT);
        expect(readFileSync(trace, "utf8")).toContain("event=exit_cut reason=deadline");
        expect(pwdFolder(fixture)).toBe(fixture.first);
        expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
        expect(await pane.captureFullScrollback()).not.toContain("Resume this session with:");
        writeFileSync(release, "");
        await pane.sendText("/quit");
        await pane.waitForPane(() => pane.recordedExitStatus() !== null, TIMEOUT);
        expect(pane.recordedExitStatus()).toBe(0);
        expect(await sessionFolders(fixture)).toContainEqual([fixture.id, fixture.first]);
        passed = true;
      } finally {
        writeFileSync(release, "");
        if (active) await active.kill();
        fixture.gateway.stop();
        if (passed) rmSync(fixture.root, { recursive: true, force: true });
        else console.error(`retained resume-folder artifacts at ${fixture.root}`);
      }
    },
    TIMEOUT * 3,
  );
}

test.skipIf(!tmuxAvailable())(
  "closing an instance whose abandoned open still finalizes hands the open off, and fx exits cleanly once it ends",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      const finalizeRelease = join(fixture.root, "finalize-release");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "session,input_loop",
      });
      // TmuxSession runs fx with the strict input-loop guard: a wait on the
      // input loop that the guard does not list ends fx.
      active = await TmuxSession.create({
        cmd: `"${FX_BIN}" --instances 2`,
        cwd: fixture.workspace,
        env: fixture.env,
        stderrPath: fixture.stderrPath,
        width: 100,
        height: 30,
      });
      await active.waitForComposer(TIMEOUT);
      await active.sendText("/resume");
      await active.waitForPane((pane) => pane.includes(NEWER) && pane.includes(OLDER), TIMEOUT);
      await active.sendKeys("Enter");
      await waitForPath(`${finalizeHeld}.1`, TIMEOUT, 10);
      // Esc gives the open up while its worker finalizes, which does not stop midway.
      await active.sendKeys("Escape");
      await waitForTrace(fixture.tracePath, "event=picker_open_cancelled reason=escape stage=finalize");
      await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume") && !stripAnsi(pane).includes(OPENING), TIMEOUT);
      await active.sendKeys("Escape");
      await active.waitForPane((pane) => !stripAnsi(pane).includes("enter resume"), TIMEOUT);

      // The close of the first instance hands the running open off with its store, without waiting for it.
      await active.sendText("/close");
      await waitForTrace(fixture.tracePath, "event=task_handed_off");
      await active.waitForPane((pane) => hasEmptyComposer(pane), TIMEOUT);
      // The composer is back while the open's finalize is still held.
      expect(existsSync(finalizeRelease)).toBe(false);

      // Once the open ended, the loop frees it.
      writeFileSync(finalizeRelease, "");
      await waitForTrace(fixture.tracePath, "event=handed_off_task_freed");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      const trace = readFileSync(fixture.tracePath, "utf8");
      expect(trace).not.toContain("blocking work on input loop");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

// The most log an open reads of one compaction cycle
// (`max_open_cycle_bytes_default` in src/core/session/session_adapter.zig),
// and what the screen and the model get in place of the turns before it.
const OPEN_CYCLE_BYTES = 20 * 1024 * 1024;
const OPEN_CUT_NOTICE = "This session is too large to load whole: fx shows the newest 20 MB of turns. Older turns stay saved.";
const OPEN_CUT_MODEL_NOTE = "Older turns of this conversation were not loaded because they are too large. Ask the person if you need them.";
const LARGE_OPEN_TIMEOUT_MS = 60_000;

test.skipIf(!tmuxAvailable())(
  "a session whose compaction failed opens at its newest turns, with a notice and a note for the model",
  async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-large-session-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home);
    mkdirSync(workspace);
    const requests: string[] = [];
    const gateway = startFakeGateway(Array.from({ length: 4 }, () => async (body: string) => {
      requests.push(body);
      return fakeGatewayFinalText("ANSWERED after the open.");
    }));
    let session: TmuxSession | undefined;
    try {
      // One cycle more than twice the bound: an open that read it whole
      // would hold every turn.
      const saved = await saveLargeSession({
        home: realpathSync(home),
        workspace: realpathSync(workspace),
        logBytes: 2.5 * OPEN_CYCLE_BYTES,
        answer: "Done.",
        fileLines: 400,
      });
      session = await TmuxSession.create({
        cmd: `${FX_BIN} --resume ${saved.id}`,
        cwd: realpathSync(workspace),
        env: {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "large-session-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 40,
        minimumHistoryLines: 200_000,
      });
      await session.waitForText(largeSessionQuestion(saved.turns), LARGE_OPEN_TIMEOUT_MS);

      // fx writes the loaded turns to scrollback a slice a frame; the
      // notice starts them, and the oldest turns stay in the log.
      await session.waitForScrollbackEscapes((escapes) => stripAnsi(escapes).includes(OPEN_CUT_NOTICE), LARGE_OPEN_TIMEOUT_MS);
      const scrollback = await session.captureFullScrollback();
      // Booleans, not the scrollback itself: it holds thousands of rows.
      expect({ notice: scrollback.includes(OPEN_CUT_NOTICE), oldest: scrollback.includes(largeSessionQuestion(1)) }).toEqual({ notice: true, oldest: false });
      expect(scrollback.indexOf("┃ Question ")).toBeGreaterThan(scrollback.indexOf(OPEN_CUT_NOTICE));

      // The model reads the note and the newest turns, not the oldest.
      await session.sendText("What did we do last?");
      await session.sendKeys("Enter");
      await session.waitForText("ANSWERED after the open.", LARGE_OPEN_TIMEOUT_MS);
      const turnRequest = requests.find((body) => body.includes("What did we do last?"));
      expect(turnRequest).toBeDefined();
      expect({
        note: turnRequest!.includes(OPEN_CUT_MODEL_NOTE),
        newest: turnRequest!.includes(largeSessionQuestion(saved.turns)),
        oldest: turnRequest!.includes(largeSessionQuestion(1)),
      }).toEqual({ note: true, newest: true, oldest: false });
    } finally {
      await session?.kill();
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  },
  4 * LARGE_OPEN_TIMEOUT_MS,
);

test.skipIf(!tmuxAvailable())(
  "a session whose compaction failed opens from /resume at its newest turns, with one notice before them",
  async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-large-session-picker-"));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(home);
    mkdirSync(workspace);
    const gateway = startFakeGateway([]);
    let session: TmuxSession | undefined;
    try {
      const saved = await saveLargeSession({
        home: realpathSync(home),
        workspace: realpathSync(workspace),
        logBytes: 2.5 * OPEN_CYCLE_BYTES,
        answer: "Done.",
        fileLines: 400,
      });
      session = await TmuxSession.create({
        cmd: FX_BIN,
        cwd: realpathSync(workspace),
        env: {
          HOME: realpathSync(home),
          AI_GATEWAY_API_KEY: "large-session-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_AUTO_UPGRADE: "0",
        },
        width: 120,
        height: 40,
        minimumHistoryLines: 200_000,
      });
      await session.waitForComposer(LARGE_OPEN_TIMEOUT_MS);
      await session.sendText("/resume");
      await session.waitForPane((pane) => stripAnsi(pane).includes("enter resume"), LARGE_OPEN_TIMEOUT_MS);
      await session.sendKeys("Enter");

      // The screen shows the newest turns first; fx then writes the loaded
      // turns to scrollback a slice a frame, the notice first.
      const newestRow = `┃ ${largeSessionQuestion(saved.turns)}`;
      await session.waitForScrollbackEscapes((escapes) => {
        const text = stripAnsi(escapes);
        return text.includes(newestRow) && text.includes(OPEN_CUT_NOTICE);
      }, LARGE_OPEN_TIMEOUT_MS);
      const scrollback = await session.captureFullScrollback();
      const noticeAt = scrollback.indexOf(OPEN_CUT_NOTICE);
      // Booleans and counts, not the scrollback itself: it holds thousands of rows.
      expect({
        notices: scrollback.split(OPEN_CUT_NOTICE).length - 1,
        firstTurnAfterNotice: noticeAt >= 0 && scrollback.indexOf("┃ Question ") > noticeAt,
        oldestAfterNotice: scrollback.slice(noticeAt).includes(largeSessionQuestion(1)),
      }).toEqual({ notices: 1, firstTurnAfterNotice: true, oldestAfterNotice: false });
    } finally {
      await session?.kill();
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  },
  4 * LARGE_OPEN_TIMEOUT_MS,
);

/// Opens the first of two instances' picker, starts the newer row's open,
/// gives it up while its finalize is held, and closes that instance, which
/// hands the still-running open off.
async function closeInstanceWhileFinalizing(fixture: ReturnType<typeof setup>, finalizeHeld: string): Promise<TmuxSession> {
  const active = await TmuxSession.create({
    cmd: `"${FX_BIN}" --instances 2`,
    cwd: fixture.workspace,
    env: fixture.env,
    stderrPath: fixture.stderrPath,
    width: 100,
    height: 30,
  });
  await active.waitForComposer(TIMEOUT);
  await active.sendText("/resume");
  await active.waitForPane((pane) => pane.includes(NEWER) && pane.includes(OLDER), TIMEOUT);
  await active.sendKeys("Enter");
  await waitForPath(`${finalizeHeld}.1`, TIMEOUT, 10);
  // Esc gives the open up while its worker finalizes, which does not stop midway.
  await active.sendKeys("Escape");
  await waitForTrace(fixture.tracePath, "event=picker_open_cancelled reason=escape stage=finalize");
  await active.waitForPane((pane) => stripAnsi(pane).includes("enter resume") && !stripAnsi(pane).includes(OPENING), TIMEOUT);
  await active.sendKeys("Escape");
  await active.waitForPane((pane) => !stripAnsi(pane).includes("enter resume"), TIMEOUT);
  await active.sendText("/close");
  await waitForTrace(fixture.tracePath, "event=task_handed_off");
  await active.waitForPane((pane) => hasEmptyComposer(pane), TIMEOUT);
  return active;
}

// From #6064's deep review: the theme hold read only the agents' opens, so a
// theme change landed while a closed instance's handed-off open still
// finalized, which reads the theme.
test.skipIf(!tmuxAvailable())(
  "a theme change waits while a closed instance's handed-off open still finalizes",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    try {
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      const finalizeRelease = join(fixture.root, "finalize-release");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "session,theme,input_loop",
      });
      active = await closeInstanceWhileFinalizing(fixture, finalizeHeld);

      turnTerminalLight(active);
      const held = await waitForTrace(fixture.tracePath, "theme_update_held reason=session_picker_open");
      expect(held).not.toContain("theme_update_settled");

      writeFileSync(finalizeRelease, "");
      await waitForTrace(fixture.tracePath, "theme_update_settled light=true");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.tracePath, "utf8")).not.toContain("blocking work on input loop");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

// From #6545's deep review: `/theme` rewrote the theme at once while a closed
// instance's handed-off finalize still read it on its worker.
test.skipIf(!tmuxAvailable())(
  "/theme waits while a closed instance's handed-off open still finalizes, and applies once it ends",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    const finalizeRelease = join(fixture.root, "finalize-release");
    try {
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "session,theme,input_loop",
      });
      active = await closeInstanceWhileFinalizing(fixture, finalizeHeld);

      await active.sendText("/theme light");
      await active.waitForPane((pane) => stripAnsi(pane).includes("theme: light"), TIMEOUT);
      // The theme the finalize reads stays as it is.
      expect(readFileSync(fixture.tracePath, "utf8")).not.toContain("event=theme_change_redraw");
      expect(readFileSync(fixture.tracePath, "utf8")).toContain("event=theme_choice_held reason=session_picker_open");
      await active.waitForPane((pane) => stripAnsi(pane).includes("light · applies once the session open ends"), TIMEOUT);
      // The choice is saved at once.
      expect(JSON.parse(readFileSync(join(fixture.home, ".fx", "settings.json"), "utf8")).theme).toBe("light");

      writeFileSync(finalizeRelease, "");
      const applied = await waitForTrace(fixture.tracePath, "event=theme_change_redraw");
      expect(applied.indexOf("event=theme_choice_applied")).toBeGreaterThan(applied.indexOf("event=theme_choice_held"));
      expect(applied.indexOf("event=theme_choice_applied")).toBeLessThan(applied.indexOf("event=theme_change_redraw"));
      await active.waitForPane((pane) => /theme: light\s*$/m.test(stripAnsi(pane)), TIMEOUT);

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.tracePath, "utf8")).not.toContain("blocking work on input loop");
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      writeFileSync(finalizeRelease, "");
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

// From #6627's deep review: the held `/theme` choice applied without the
// check `/theme` makes, so a theme file that broke while the choice waited
// took the place of the current theme and showed as a theme of the other
// mode, and the held note stayed in the footer.
test.skipIf(!tmuxAvailable())(
  "a held /theme choice whose file broke while it waited keeps the current theme and says why once",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    const finalizeRelease = join(fixture.root, "finalize-release");
    try {
      writeFileSync(fixture.release, "");
      const themeFile = join(fixture.home, ".fx", "themes", "holdme.json");
      mkdirSync(join(fixture.home, ".fx", "themes"), { recursive: true });
      writeFileSync(themeFile, JSON.stringify({ type: "dark", background: "#0b3d0b" }));
      const finalizeHeld = join(fixture.root, "finalize-held");
      Object.assign(fixture.env, {
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "session,theme,input_loop",
      });
      active = await closeInstanceWhileFinalizing(fixture, finalizeHeld);

      await active.sendText("/theme holdme");
      await active.waitForPane((pane) => stripAnsi(pane).includes("holdme · applies once the session open ends"), TIMEOUT);
      writeFileSync(themeFile, '{"type":"dark","colors":');

      writeFileSync(finalizeRelease, "");
      await active.waitForPane((pane) => stripAnsi(pane).includes("holdme.json is not valid JSON, so fx keeps"), TIMEOUT);
      expect(readFileSync(fixture.tracePath, "utf8")).toContain("event=theme_choice_refused reason=does_not_load");
      const pane = stripAnsi(await active.capturePane());
      expect(pane).not.toContain("not a dark theme");
      expect(pane).not.toContain("applies once the session open ends");
      // The current theme stays, so nothing draws in another.
      expect(readFileSync(fixture.tracePath, "utf8")).not.toContain("event=theme_change_redraw");

      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      writeFileSync(finalizeRelease, "");
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);

// From #6064's deep review: past the exit's handover a closed instance's
// finalize still ran, and the exit freed the named theme it read.
test.skipIf(!tmuxAvailable())(
  "the exit keeps the named theme while a finalize it left past the handover still reads it",
  async () => {
    const fixture = setup();
    let active: TmuxSession | null = null;
    let passed = false;
    const finalizeRelease = join(fixture.root, "finalize-release");
    try {
      writeFileSync(fixture.release, "");
      const finalizeHeld = join(fixture.root, "finalize-held");
      Object.assign(fixture.env, {
        FX_THEME: "geist",
        FX_TEST_SESSION_FINALIZE_HELD: finalizeHeld,
        FX_TEST_SESSION_FINALIZE_RELEASE: finalizeRelease,
        FX_TRACE_SCOPES: "session,theme,shutdown",
      });
      active = await closeInstanceWhileFinalizing(fixture, finalizeHeld);

      // The finalize stays held, so the exit leaves it past the handover.
      await active.sendText("/quit");
      expect(await active.waitForSessionEnd()).toBe(true);
      await active.kill();
      active = null;
      const trace = readFileSync(fixture.tracePath, "utf8");
      expect(trace).toContain("event=handed_off_tasks_left_at_exit count=1");
      expect(trace).toContain("event=applied_themes_left reason=handed_off_finalize");
      expect(trace.indexOf("event=handed_off_tasks_left_at_exit")).toBeLessThan(trace.indexOf("event=applied_themes_left"));
      expect(readFileSync(fixture.stderrPath, "utf8")).toBe("");
      passed = true;
    } finally {
      writeFileSync(finalizeRelease, "");
      if (active) await active.kill();
      fixture.gateway.stop();
      if (passed) rmSync(fixture.root, { recursive: true, force: true });
      else console.error(`retained resume-open artifacts at ${fixture.root}`);
    }
  },
  TIMEOUT * 3,
);
