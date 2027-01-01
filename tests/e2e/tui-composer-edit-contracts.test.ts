import { afterEach, expect, setSystemTime, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  type FSWatcher,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
  watch,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { FX_BIN, fxChildEnv, makeSkillFixtureRoot } from "../evals/eval-helpers";
import {
  composerContains,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  hasEmptyComposer,
  heldFakeGatewayFinalText,
  lastComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  tmuxRawPasteFlags,
  turnSettled,
  shellQuote,
} from "./tmux-helpers";
import { catalogMenuItemCount } from "./tui-render-assertions";
import { bunSpawnFx, bunSpawnFxSync } from "./fx-spawn";
import { writtenBytesHolding } from "./tape-writes";
import { shownFileState } from "./fixtures/shared-helpers";

const HAS_TMUX = tmuxAvailable();
const tmuxTest = test.skipIf(!HAS_TMUX);
const TIMEOUT = 90_000;
// Half the test's timeout, so a wait that never ends fails with what it
// waited for while the test can still report it.
const WAIT_TIMEOUT_MS = TIMEOUT / 2;
const COMPOSER_LIMIT_PASTE_TIMEOUT = TIMEOUT * 3;
const COMPOSER_BYTE_LIMIT = 8 * 1024 * 1024;
const PASTE_START = ["1b", "5b", "32", "30", "30", "7e"] as const;
const PASTE_END = ["1b", "5b", "32", "30", "31", "7e"] as const;
const SUFFIX_IGNORED_NOTICE = "Input that arrived right after the paste was ignored.";
const UNSUPPORTED_BYTES_NOTICE = "Pasted text contains unsupported bytes and was not added to the draft.";
const CLIPBOARD_CHECK_TRACE = "composer paste empty action=clipboard_image";
const MENU_BORROW_TRACE = "composer paste empty action=none reason=menu_borrows_composer";
const SEARCH_NO_TEXT_NOTICE = "The search takes only text, and the clipboard holds no text";
const CONTROL_ONLY_PASTE_TRACE = "composer paste dropped bytes=2 reason=unsupported_bytes";
const STALLED_PASTE_NOTICE = "The paste stopped before it finished, so fx dropped it. Paste again.";
const COMPACT_MENU_PASTE_NOTICE = "Paste not added while a menu is open; paste again";
const MANAGED_REVIEW_BODY = "GROUP_C_MANAGED_REVIEW_BODY";
const WORKSPACE_REVIEW_BODY = "GROUP_C_WORKSPACE_REVIEW_BODY";

let session: TmuxSession | null = null;
let root: string | null = null;
let stderrPath: string | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
let fixtureImagePath: string | null = null;
let ptyFx: ReturnType<typeof Bun.spawn> | null = null;
let keyCheck: ReturnType<typeof startHeldKeyCheck> | null = null;
// The trace of a test that holds a key save.
let keySaveTraceDir: string | null = null;
// How to close each wait that is still open: its watcher and its deadline. A
// test can end while a wait still waits, and afterEach closes it.
const openWaits = new Set<() => void>();

function closeWaits(): void {
  for (const close of [...openWaits]) close();
}

function openWaitCount(): number {
  return openWaits.size;
}

afterEach(async () => {
  closeWaits();
  await session?.kill();
  session = null;
  ptyFx?.kill();
  await ptyFx?.exited;
  ptyFx = null;
  keyCheck?.release();
  keyCheck?.stop();
  keyCheck = null;
  if (keySaveTraceDir) rmSync(keySaveTraceDir, { recursive: true, force: true });
  keySaveTraceDir = null;
  gateway?.stop();
  gateway = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
  stderrPath = null;
  fixtureImagePath = null;
});

async function startFx(
  withGateway: boolean,
  responseCount = 1,
  duplicateReview = false,
  traceScopes?: string,
  tapePath?: (root: string) => string,
  extraEnv: Record<string, string> = {},
  /// Words that run fx, such as a wrapper that blocks a signal.
  launchPrefix = "",
  /// The model's first reply, which the test holds, so its turn runs.
  heldReply?: ReturnType<typeof heldFakeGatewayFinalText>,
): Promise<TmuxSession> {
  root = makeSkillFixtureRoot();
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  // fx reads the clipboard by running `osascript`, `pbpaste`, or `xclip` from
  // PATH. These stubs stand in for them, so no test reads the developer's
  // clipboard. The image read reports no image. The text reads serve the state
  // files that setFakeClipboardText and setFakeClipboardFailure write.
  const binDir = join(root, "bin");
  const clipboardDir = join(root, "clipboard");
  mkdirSync(binDir);
  mkdirSync(clipboardDir);
  const clipboardTextShim = [
    "#!/bin/sh",
    `state="${clipboardDir}"`,
    // A copy, pbcopy or xclip without -o, notes its start, waits while the
    // test holds it (well under fx's 2 second limit), then keeps what it
    // read, or fails.
    `copying=0`,
    `[ "$(basename "$0")" = pbcopy ] && copying=1`,
    `if [ "$(basename "$0")" = xclip ]; then copying=1; for arg in "$@"; do [ "$arg" = -o ] && copying=0; done; fi`,
    `if [ $copying = 1 ]; then`,
    `  echo $$ >> "$state/copy-started"`,
    `  i=0; while [ -f "$state/copy-hold" ] && [ $i -lt 120 ]; do sleep 0.01; i=$((i+1)); done`,
    `  if [ -f "$state/copy-fail" ]; then cat > /dev/null; exit 1; fi`,
    `  cat >> "$state/copied"; printf '\\n' >> "$state/copied"; exit 0`,
    `fi`,
    `if [ -f "$state/fail" ]; then echo "clipboard helper failed" >&2; exit 2; fi`,
    // A clipboard that holds only an image has no text: xclip says so and
    // fails, and pbpaste prints nothing.
    `if [ -f "$state/image-only" ]; then`,
    `  if [ "$(basename "$0")" = xclip ]; then echo "Error: target STRING not available" >&2; exit 1; fi`,
    `  exit 0`,
    `fi`,
    `if [ -f "$state/text" ]; then cat "$state/text"; fi`,
  ].join("\n") + "\n";
  // Every clipboard text read leaves a line, so a test can show none ran. A
  // copy ends before that line, so it leaves none.
  const clipboardTextShimWithLog = clipboardTextShim.replace(
    `if [ -f "$state/fail" ]`,
    `echo read >> "${clipboardDir}/reads"\nif [ -f "$state/fail" ]`,
  );
  writeShim(binDir, "osascript", "#!/bin/sh\nexit 1\n");
  writeShim(binDir, "pbpaste", clipboardTextShimWithLog);
  writeShim(binDir, "pbcopy", clipboardTextShimWithLog);
  writeShim(binDir, "xclip", clipboardTextShimWithLog);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({}),
  );
  stderrPath = join(root, "stderr.log");
  writeFileSync(stderrPath, "");
  const tracePath = traceScopes ? join(root, "trace.log") : undefined;
  if (tracePath) writeFileSync(tracePath, "");
  fixtureImagePath = join(workspace, "i.png");
  writeFileSync(
    fixtureImagePath,
    Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
      "base64",
    ),
  );
  writeFileSync(join(workspace, "target.txt"), "target\n");
  const skillRoot = join(home, ".fx", "skills", "review");
  mkdirSync(skillRoot, { recursive: true });
  writeFileSync(
    join(skillRoot, "SKILL.md"),
    `---\nname: review\ndescription: Review the current change\n---\n${MANAGED_REVIEW_BODY}\n`,
  );
  if (duplicateReview) {
    const workspaceSkillRoot = join(workspace, ".fx", "skills", "review-workspace");
    mkdirSync(workspaceSkillRoot, { recursive: true });
    writeFileSync(
      join(workspaceSkillRoot, "SKILL.md"),
      `---\nname: review\ndescription: Review from the workspace\n---\n${WORKSPACE_REVIEW_BODY}\n`,
    );
  }

  if (withGateway) {
    gateway = startFakeGateway(
      Array.from(
        { length: responseCount },
        (_, index) => index === 0 && heldReply
          ? () => heldReply.response
          : fakeGatewayFinalText(`edit contract complete ${index + 1}`),
      ),
      {
        models: [{
          id: FAKE_GATEWAY_MODEL,
          type: "language",
          tags: ["vision", "file-input", "tool-use"],
          // Exercise composer byte limits independently of context compaction.
          context_window: 16_000_000,
          max_tokens: 64_000,
        }],
      },
    );
  }

  session = await TmuxSession.create({
    cmd: launchPrefix ? `${launchPrefix} ${shellQuote(FX_BIN)}` : shellQuote(FX_BIN),
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: withGateway ? "fake-edit-contract-key" : undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway?.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway?.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: gateway
        ? `${gateway.baseUrl}/coding-agent/v1/models`
        : undefined,
      FX_MODEL: withGateway ? FAKE_GATEWAY_MODEL : undefined,
      FX_AUTO_UPGRADE: "0",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: traceScopes,
      FX_RECORD: tapePath?.(root!),
      PATH: `${binDir}:${process.env.PATH ?? ""}`,
      ...extraEnv,
    },
    width: 112,
    height: 32,
    stderrPath,
  });
  await session.waitForComposer(TIMEOUT);
  return session;
}

function writeShim(dir: string, name: string, script: string): void {
  writeFileSync(join(dir, name), script);
  chmodSync(join(dir, name), 0o755);
}

/// The text the fake clipboard holds. An empty string is an empty clipboard.
function setFakeClipboardText(text: string): void {
  const clipboardDir = join(root!, "clipboard");
  rmSync(join(clipboardDir, "fail"), { force: true });
  rmSync(join(clipboardDir, "image-only"), { force: true });
  writeFileSync(join(clipboardDir, "text"), text);
}

/// Makes the fake clipboard hold only an image, so its text reads find none.
function setFakeClipboardImageOnly(): void {
  const clipboardDir = join(root!, "clipboard");
  rmSync(join(clipboardDir, "text"), { force: true });
  writeFileSync(join(clipboardDir, "image-only"), "");
}

/// How many times fx ran the fake clipboard's text read.
function fakeClipboardTextReads(): number {
  const log = join(root!, "clipboard", "reads");
  return existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean).length : 0;
}

/// Makes the fake clipboard's text read exit 2 with its own stderr.
function setFakeClipboardFailure(): void {
  writeFileSync(join(root!, "clipboard", "fail"), "");
}

function clipboardStatePath(name: string): string {
  return join(root!, "clipboard", name);
}

/// Holds each copy the fake clipboard starts until releaseFakeCopies, or
/// for about 1.2 seconds at most.
function holdFakeCopies(): void {
  writeFileSync(clipboardStatePath("copy-hold"), "");
}

function releaseFakeCopies(): void {
  rmSync(clipboardStatePath("copy-hold"), { force: true });
}

function failFakeCopies(fail: boolean): void {
  if (fail) writeFileSync(clipboardStatePath("copy-fail"), "");
  else rmSync(clipboardStatePath("copy-fail"), { force: true });
}

/// What the fake clipboard's copies kept, each followed by a line break.
function fakeCopies(): string {
  const path = clipboardStatePath("copied");
  return existsSync(path) ? readFileSync(path, "utf8") : "";
}

function fakeCopyStarts(): number {
  const path = clipboardStatePath("copy-started");
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean).length : 0;
}

/// The box text that the new session's draft file keeps, or null when it
/// keeps none (`draft_saver.zig`).
function newSessionDraft(): string | null {
  const draftsRoot = join(root!, "home", ".fx", "drafts");
  if (!existsSync(draftsRoot)) return null;
  for (const name of readdirSync(draftsRoot)) {
    const path = join(draftsRoot, name, "draft.json");
    if (existsSync(path)) return JSON.parse(readFileSync(path, "utf8")).text;
  }
  return null;
}

async function waitUntil(check: () => boolean, timeoutMs = TIMEOUT): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return true;
    await Bun.sleep(20);
  }
  return check();
}

// Cmd+A, Cmd+C, and Cmd+X, as a terminal with the kitty keyboard protocol
// sends them.
const CMD_A = ["1b", "5b", "39", "37", "3b", "39", "75"];
const CMD_C = ["1b", "5b", "39", "39", "3b", "39", "75"];
const CMD_X = ["1b", "5b", "31", "32", "30", "3b", "39", "75"];

/// The folders fx captures prompt images into, outside the session store,
/// until a turn saves them (D44).
function imageSnapshotDirs(): string[] {
  const tmp = realpathSync("/tmp");
  return readdirSync(tmp).filter((name) => name.startsWith("fx-image-snapshots-")).map((name) => join(tmp, name));
}

/// The image this run captured: the one snapshot folder made since `before`.
function historyImageSnapshotPath(before: Set<string>): string {
  const made = imageSnapshotDirs().filter((dir) => !before.has(dir));
  expect(made).toHaveLength(1);
  const imageDir = made[0]!;
  const snapshotNames = readdirSync(imageDir)
    .filter((name) => name.endsWith(".bin"));
  expect(snapshotNames).toHaveLength(1);
  return join(imageDir, snapshotNames[0]!);
}

async function waitForGatewayRequest(count = 1): Promise<void> {
  await waitForGatewayRequestWithin(WAIT_TIMEOUT_MS, count);
}

async function waitForCompletedTurn(active: TmuxSession, count: number): Promise<void> {
  await active.waitForPane(
    (pane) =>
      pane.includes(`edit contract complete ${count}`) &&
      hasEmptyComposer(pane) &&
      !pane.includes("esc interrupt") &&
      turnSettled(pane),
    TIMEOUT,
  );
}

async function waitForGatewayRequestWithin(
  timeout: number,
  count = 1,
): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeout) {
    if ((gateway?.requestCount() ?? 0) >= count) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for fake Gateway request");
}

async function waitForModelRequest(count = 1): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < WAIT_TIMEOUT_MS) {
    if ((gateway?.modelRequests.length ?? 0) >= count) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for fake Gateway model request");
}

async function waitForTraceOrExit(
  active: TmuxSession,
  expected: string,
  timeout = WAIT_TIMEOUT_MS,
): Promise<void> {
  const tracePath = join(root!, "trace.log");
  const started = Date.now();
  while (Date.now() - started < timeout) {
    if (!active.isAlive()) return;
    if (readFileSync(tracePath, "utf8").includes(expected)) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for trace: ${expected}`);
}

/// A clock for a wait that checks Date.now(): each check moves it past the
/// next deadline, first `WAIT_TIMEOUT_MS`, then the test's own timeout.
function clockPastDeadlines(): { check: () => void; checks: () => number } {
  const started = Date.now();
  let checks = 0;
  return {
    check: () => {
      checks += 1;
      setSystemTime(started + (checks === 1 ? WAIT_TIMEOUT_MS : TIMEOUT) + 1_000);
    },
    checks: () => checks,
  };
}

// Without a deadline of their own, these waits would give up only at the
// test's own timeout and never say what they waited for.
test("waitForTraceOrExit gives up at WAIT_TIMEOUT_MS when no timeout is given", async () => {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-edit-contracts-")));
  writeFileSync(join(root, "trace.log"), "");
  const clock = clockPastDeadlines();
  const active = {
    isAlive: () => {
      clock.check();
      return true;
    },
  } as unknown as TmuxSession;
  try {
    const failure = await waitForTraceOrExit(active, "a line that never comes").then(
      () => null,
      (error: Error) => error,
    );
    expect(failure?.message).toBe("Timed out waiting for trace: a line that never comes");
    expect(clock.checks()).toBe(1);
  } finally {
    setSystemTime();
  }
}, 5_000);

test("waitForModelRequest and waitForGatewayRequest give up at WAIT_TIMEOUT_MS", async () => {
  const clock = clockPastDeadlines();
  try {
    gateway = {
      get modelRequests() {
        clock.check();
        return [];
      },
      stop: () => {},
    } as unknown as ReturnType<typeof startFakeGateway>;
    expect((await waitForModelRequest().then(() => null, (error: Error) => error))?.message).toBe(
      "Timed out waiting for fake Gateway model request",
    );
    expect(clock.checks()).toBe(1);

    const requests = clockPastDeadlines();
    gateway = {
      requestCount: () => {
        requests.check();
        return 0;
      },
      stop: () => {},
    } as unknown as ReturnType<typeof startFakeGateway>;
    expect((await waitForGatewayRequest().then(() => null, (error: Error) => error))?.message).toBe(
      "Timed out waiting for fake Gateway request",
    );
    expect(requests.checks()).toBe(1);
  } finally {
    setSystemTime();
  }
}, 5_000);

function userParts(requestIndex = 0): Array<{
  type: string;
  text?: string;
}> {
  const body = JSON.parse(gateway!.requests[requestIndex]!.body) as {
    prompt: Array<{
      role: string;
      content: Array<{ type: string; text?: string }>;
    }>;
  };
  const message = body.prompt.findLast((entry) => entry.role === "user");
  return message?.content ?? [];
}

// The request names each attached image's saved file ahead of the prompt.
const IMAGE_LOCATION_NOTES = /^(\[Image #\d+ \(image\/[a-z]+\) [^\n]*\]\n)+/;

function requestUserText(requestIndex: number): string {
  return userParts(requestIndex).find((part) => part.type === "text")?.text ??
    "";
}

// A named skill's text follows the typed prompt on the turn's message (D95 in
// tests/tla/session_manager/system-design.md).
const NAMED_SKILL_TEXT = /\n\nExplicitly invoked skill content for this query:\n[\s\S]*$/;

function finalUserText(requestIndex = 0): string {
  return requestUserText(requestIndex).replace(IMAGE_LOCATION_NOTES, "").replace(NAMED_SKILL_TEXT, "");
}

function imageLocationNotes(requestIndex = 0): string {
  return requestUserText(requestIndex).match(IMAGE_LOCATION_NOTES)?.[0] ?? "";
}

function nestedText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(nestedText).join("");
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    return [
      nestedText(value.text),
      nestedText(value.value),
      nestedText(value.content),
    ].join("");
  }
  return "";
}

function gatewayPromptText(requestIndex = 0): string {
  const body = JSON.parse(gateway!.requests[requestIndex]!.body) as {
    prompt: Array<{ content: unknown }>;
  };
  return body.prompt.map((message) => nestedText(message.content)).join("\n");
}

function expectCleanRuntime(active: TmuxSession): void {
  expect(active.isAlive()).toBe(true);
  expect(readFileSync(stderrPath!, "utf8")).toBe("");
}

function textHex(text: string): string[] {
  return Array.from(new TextEncoder().encode(text), (byte) =>
    byte.toString(16).padStart(2, "0")
  );
}

async function pasteExact(active: TmuxSession, text: string): Promise<void> {
  await active.sendHexBytes([
    ...PASTE_START,
    ...textHex(text),
    ...PASTE_END,
  ]);
}

/// Pastes `text` and presses `key` in one tmux command, so the key reaches fx
/// right behind the paste's end marker, as when a user presses a key while a
/// large paste is still arriving.
function pasteThenKey(active: TmuxSession, text: string, key: string): void {
  const buffer = `${active.name}-paste-then-key`;
  active.run(["load-buffer", "-b", buffer, "-"], {
    input: text,
    stdio: ["pipe", "pipe", "pipe"],
  });
  active.run([
    "paste-buffer", "-d", "-p", "-b", buffer, "-t", active.name,
    ";", "send-keys", "-t", active.name, key,
  ], { stdio: "pipe" });
}

/// Writes `bytes` to the pane in one tmux write, markers and line feeds as
/// they are, as a terminal that frames the paste itself would.
function writeRawBytes(active: TmuxSession, bytes: string): void {
  const buffer = `${active.name}-raw-bytes`;
  active.run(["load-buffer", "-b", buffer, "-"], {
    input: bytes,
    stdio: ["pipe", "pipe", "pipe"],
  });
  active.run([
    "paste-buffer", ...tmuxRawPasteFlags(), "-d", "-r", "-b", buffer, "-t", active.name,
  ], { stdio: "pipe" });
}

async function selectReviewSkill(
  active: TmuxSession,
  selectWorkspace = false,
): Promise<void> {
  await active.sendLiteralText("$review");
  await active.waitForText("enter use", TIMEOUT);
  if (selectWorkspace) await active.sendKeys("Down");
  await active.sendKeys("Enter");
}

tmuxTest(
  "composer shortcuts pressed immediately after Escape preserve input order",
  async () => {
    const active = await startFx(true, 2);

    await active.sendLiteralText("abc");
    await active.sendHexBytes(["1b", "01", "58"]);
    await active.sendKeys("Enter");
    await waitForGatewayRequest(1);
    expect(finalUserText(0)).toBe("Xabc");

    await waitForCompletedTurn(active, 1);
    await active.sendLiteralText("/");
    await active.sendHexBytes(["1b", "15", ...textHex("after")]);
    await active.sendKeys("Enter");
    await waitForGatewayRequest(2);
    expect(finalUserText(1)).toBe("after");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "composer shortcuts pressed immediately after two quick Escapes preserve input order",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const tracePath = join(root!, "trace.log");
    try {
      // With the slash menu open on `/`, Esc #1 closes the menu, Esc #2 arms
      // double-Esc clear, Ctrl+U removes `/`, and `after` stays in the composer.
      await active.sendLiteralText("/");
      await active.waitForText("esc close", WAIT_TIMEOUT_MS);
      await active.sendHexBytes(["1b", "1b", "15", ...textHex("after")]);
      const afterCtrlU = await active.waitForPane(
        (pane) => lastComposerLine(pane)?.includes("after") ?? false,
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(afterCtrlU)).toBe("┃ after");
      expect(afterCtrlU).not.toContain("esc close");

      // With a plain draft, both Escs clear `abc` via double-Esc (not leaving
      // `abc` for Ctrl+A to yield `Xabc`), then Ctrl+A and `X` leave `X`.
      await active.sendHexBytes(["15"]);
      await active.waitForPane(hasEmptyComposer, WAIT_TIMEOUT_MS);
      await active.sendLiteralText("abc");
      await active.waitForPane((pane) => lastComposerLine(pane) === "┃ abc", WAIT_TIMEOUT_MS);
      await active.sendHexBytes(["1b", "1b", "01", "58"]);
      const afterCtrlA = await active.waitForPane(
        (pane) => lastComposerLine(pane)?.includes("X") ?? false,
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(afterCtrlA)).toBe("┃ X");
      expect(readFileSync(tracePath, "utf8")).toContain("draft cleared reason=double_escape");

      // With the slash menu open on `/`, Esc #1 closes it, Esc #2 arms clear,
      // and Ctrl+A moves before `/` so `X` yields `X/`.
      await active.sendHexBytes(["15"]);
      await active.waitForPane(hasEmptyComposer, WAIT_TIMEOUT_MS);
      await active.sendLiteralText("/");
      await active.waitForText("esc close", WAIT_TIMEOUT_MS);
      await active.sendHexBytes(["1b", "1b", "01", "58"]);
      const afterSlashCtrlA = await active.waitForPane(
        (pane) => lastComposerLine(pane)?.includes("X") ?? false,
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(afterSlashCtrlA)).toBe("┃ X/");
      expect(afterSlashCtrlA).not.toContain("esc close");

      // With `abc`, both Escs clear it via double-Esc, and Ctrl+C right after
      // arms the exit hint instead of being dropped or clearing as ctrl_c.
      // Move to end first: after `X/` the cursor sits before `/`, so bare Ctrl+U leaves `/` and reopens the slash menu.
      await active.sendHexBytes(["05", "15"]);
      await active.waitForPane(hasEmptyComposer, WAIT_TIMEOUT_MS);
      await active.sendLiteralText("abc");
      await active.waitForPane((pane) => lastComposerLine(pane) === "┃ abc", WAIT_TIMEOUT_MS);
      await active.sendHexBytes(["1b", "1b", "03"]);
      const afterCtrlC = await active.waitForText(/ctrl\+c/i, WAIT_TIMEOUT_MS);
      expect(lastComposerLine(afterCtrlC)).toBe("┃");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace.match(/draft cleared reason=double_escape/g)?.length).toBe(2);
      expect(trace).not.toContain("draft cleared reason=ctrl_c");
      expect(trace).toContain("ctrl_c_exit_hint_armed");

      expectCleanRuntime(active);
    } catch (error) {
      const trace = readFileSync(tracePath, "utf8").trim();
      throw new Error(
        `${error instanceof Error ? error.message : String(error)}\ntrace=${tracePath}\n${trace || "(empty)"}`,
        { cause: error },
      );
    }
  },
  TIMEOUT,
);

tmuxTest(
  "typed key pressed immediately after two quick Escapes is not lost",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const tracePath = join(root!, "trace.log");
    try {
      await active.sendLiteralText("abc");
      await active.waitForPane((pane) => lastComposerLine(pane) === "┃ abc", WAIT_TIMEOUT_MS);
      await active.sendHexBytes(["1b", "1b", "78", "79"]);
      const pane = await active.waitForPane(
        (pane) => lastComposerLine(pane)?.includes("y") ?? false,
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(pane)).toBe("┃ xy");
      expect(readFileSync(tracePath, "utf8")).toContain("draft cleared reason=double_escape");

      // Option+Left (`\x1b\x1b[D`) still moves left by a word instead of clearing.
      await active.sendHexBytes(["15"]);
      await active.waitForPane(hasEmptyComposer, WAIT_TIMEOUT_MS);
      await active.sendLiteralText("one two");
      await active.waitForPane((pane) => lastComposerLine(pane) === "┃ one two", WAIT_TIMEOUT_MS);
      await active.sendHexBytes(["1b", "1b", "5b", "44", "58"]);
      const afterOptLeft = await active.waitForPane(
        (pane) => lastComposerLine(pane)?.includes("X") ?? false,
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(afterOptLeft)).toBe("┃ one Xtwo");
      expect(readFileSync(tracePath, "utf8").match(/draft cleared reason=double_escape/g)?.length).toBe(1);

      expectCleanRuntime(active);
    } catch (error) {
      const trace = readFileSync(tracePath, "utf8").trim();
      throw new Error(
        `${error instanceof Error ? error.message : String(error)}\ntrace=${tracePath}\n${trace || "(empty)"}`,
        { cause: error },
      );
    }
  },
  TIMEOUT,
);

tmuxTest(
  "two quick Escapes during a running turn cancel it and keep the next key",
  async () => {
    const heldReply = heldFakeGatewayFinalText();
    const active = await startFx(true, 1, false, "input", undefined, {}, "", heldReply);
    const tracePath = join(root!, "trace.log");
    try {
      await active.sendText("hold");
      await waitForGatewayRequest(1);
      await active.waitForPane(
        (pane) => !turnSettled(pane) && hasEmptyComposer(pane),
        WAIT_TIMEOUT_MS,
      );

      // Replaying the second Esc from pending_double_escape must preserve
      // cancel_pending so the running turn cancels, then replay `x` and `y`.
      await active.sendHexBytes(["1b", "1b", "78", "79"]);
      const pane = await active.waitForPane(
        (p) =>
          p.includes("▪ Cancelled") &&
          !p.includes("Cancelling") &&
          !p.includes("esc interrupt") &&
          turnSettled(p) &&
          (lastComposerLine(p)?.includes("y") ?? false),
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(pane)).toBe("┃ xy");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace.match(/event=esc_interrupt_armed target=active_operation/g)?.length).toBe(1);
      expect(trace.match(/cancel active operation queued=0/g)?.length).toBe(1);
      expect(trace).not.toContain("draft cleared reason=double_escape");
      expect(trace).not.toContain("draft cleared reason=ctrl_c");
      expect(gateway!.requests).toHaveLength(1);
      expectCleanRuntime(active);
    } catch (error) {
      const trace = readFileSync(tracePath, "utf8").trim();
      throw new Error(
        `${error instanceof Error ? error.message : String(error)}\ntrace=${tracePath}\n${trace || "(empty)"}`,
        { cause: error },
      );
    } finally {
      heldReply.dispose();
    }
  },
  TIMEOUT,
);

tmuxTest(
  "double Escape followed by random keys preserves every non-introducer across 20 fixed seeds",
  async () => {
    const mulberry32 = (seed: number) => () => {
      seed = (seed + 0x6d2b79f5) | 0;
      let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
    const countMatches = (text: string, re: RegExp): number => text.match(re)?.length ?? 0;

    type InitialState = { kind: "plain"; text: string } | { kind: "slash"; text: "/" } | { kind: "empty"; text: "" };
    type TrailingKey = { name: string; hex: readonly string[]; kind: "char" | "cr" | "bs" | "ctrl_a" | "ctrl_e" | "ctrl_u" | "ctrl_c" | "opt_left"; ch?: string };

    const INITIAL_STATES: readonly InitialState[] = [
      { kind: "plain", text: "abc" },
      { kind: "plain", text: "one two" },
      { kind: "plain", text: "keep" },
      { kind: "slash", text: "/" },
      { kind: "empty", text: "" },
    ];
    const BASE_KEYS: readonly TrailingKey[] = [
      { name: "x", hex: ["78"], kind: "char", ch: "x" },
      { name: "k", hex: ["6b"], kind: "char", ch: "k" },
      { name: "/", hex: ["2f"], kind: "char", ch: "/" },
      { name: "b", hex: ["62"], kind: "char", ch: "b" },
      { name: "f", hex: ["66"], kind: "char", ch: "f" },
      { name: "d", hex: ["64"], kind: "char", ch: "d" },
      { name: "cr", hex: ["0d"], kind: "cr" },
      { name: "bs", hex: ["7f"], kind: "bs" },
      { name: "ctrl_a", hex: ["01"], kind: "ctrl_a" },
      { name: "ctrl_e", hex: ["05"], kind: "ctrl_e" },
      { name: "ctrl_u", hex: ["15"], kind: "ctrl_u" },
      { name: "ctrl_c", hex: ["03"], kind: "ctrl_c" },
    ];
    const OPT_LEFT: TrailingKey = { name: "opt_left", hex: ["5b", "44"], kind: "opt_left" };
    const MARKER = "Z";
    const MARKER_HEX = "5a";

    const active = await startFx(true, 1, false, "input");
    const tracePath = join(root!, "trace.log");
    const sendHexNow = (bytes: readonly string[]) => {
      active.run(["send-keys", "-t", active.name, "-H", ...bytes], { stdio: "pipe" });
    };

    let currentSeed = 0;
    let currentStep = 0;
    let currentDesc = "init";
    try {
      for (let i = 0; i < 20; i++) {
        currentSeed = (0x5eed_1b01 + i) >>> 0;
        const rng = mulberry32(currentSeed);
        rng(); // Discard the first draw to avoid adjacent-seed correlation.
        const stepCount = 3 + Math.floor(rng() * 2);
        for (let step = 0; step < stepCount; step++) {
          currentStep = step;
          const initial = INITIAL_STATES[Math.floor(rng() * INITIAL_STATES.length)]!;
          const split = rng() < 0.5;
          const eligible = BASE_KEYS.filter((k) =>
            !(initial.kind === "slash" && (k.kind === "cr" || k.kind === "ctrl_c")),
          );
          const useOptLeft = initial.text === "one two" && !split && rng() < 0.35;
          const key = useOptLeft ? OPT_LEFT : eligible[Math.floor(rng() * eligible.length)]!;
          currentDesc = `initial=${initial.kind}:${JSON.stringify(initial.text)} key=${key.name} mode=${split ? "split" : "burst"}`;

          if (initial.kind === "plain") {
            await active.sendLiteralText(initial.text);
            await active.waitForPane(
              (p) => lastComposerLine(p) === `┃ ${initial.text}`,
              WAIT_TIMEOUT_MS,
            );
          } else if (initial.kind === "slash") {
            await active.sendLiteralText("/");
            await active.waitForPane(
              (p) => p.includes("esc close") && lastComposerLine(p) === "┃ /",
              WAIT_TIMEOUT_MS,
            );
          } else {
            await active.waitForPane(
              (p) => hasEmptyComposer(p) && !p.includes("esc close"),
              WAIT_TIMEOUT_MS,
            );
          }

          const beforeTrace = readFileSync(tracePath, "utf8");
          const beforeDoubleEsc = countMatches(beforeTrace, /draft cleared reason=double_escape/g);
          const beforeCtrlCArmed = countMatches(beforeTrace, /ctrl_c_exit_hint_armed/g);

          const tailHex = key.kind === "ctrl_c" ? [...key.hex] : [...key.hex, MARKER_HEX];
          if (split) {
            await active.sendHexBytes(["1b", "1b"]);
            await active.sendHexBytes(tailHex);
          } else {
            await active.sendHexBytes(["1b", "1b", ...tailHex]);
          }

          const expectedDoubleEscDelta = initial.kind === "plain" && key.kind !== "opt_left" ? 1 : 0;

          if (key.kind === "ctrl_c") {
            const pane = await active.waitForText(/ctrl\+c/i, WAIT_TIMEOUT_MS);
            expect(lastComposerLine(pane)).toBe("┃");
            expect(pane).not.toContain("esc close");
            const afterTrace = readFileSync(tracePath, "utf8");
            expect(countMatches(afterTrace, /draft cleared reason=double_escape/g) - beforeDoubleEsc).toBe(expectedDoubleEscDelta);
            expect(afterTrace).not.toContain("draft cleared reason=ctrl_c");
            expect(countMatches(afterTrace, /ctrl_c_exit_hint_armed/g) - beforeCtrlCArmed).toBe(1);
            // Disarm the exit hint before resetting so a later Ctrl+C cannot exit fx.
            await active.sendLiteralText(MARKER);
            await active.waitForPane(
              (p) => lastComposerLine(p) === `┃ ${MARKER}` && !/ctrl\+c/i.test(p),
              WAIT_TIMEOUT_MS,
            );
          } else {
            let expectedComposer: string;
            if (key.kind === "opt_left") {
              expectedComposer = `┃ one ${MARKER}two`;
            } else if (initial.kind === "slash") {
              switch (key.kind) {
                case "char": expectedComposer = `┃ /${key.ch}${MARKER}`; break;
                case "bs":
                case "ctrl_u": expectedComposer = `┃ ${MARKER}`; break;
                case "ctrl_a": expectedComposer = `┃ ${MARKER}/`; break;
                case "ctrl_e": expectedComposer = `┃ /${MARKER}`; break;
                default: throw new Error(`unexpected key on slash: ${key.name}`);
              }
            } else {
              expectedComposer = key.kind === "char" ? `┃ ${key.ch}${MARKER}` : `┃ ${MARKER}`;
            }
            const pane = await active.waitForPane(
              (p) => lastComposerLine(p)?.includes(MARKER) ?? false,
              WAIT_TIMEOUT_MS,
            );
            expect(lastComposerLine(pane)).toBe(expectedComposer);
            if (key.name !== "/") expect(pane).not.toContain("esc close");
            expect(pane).not.toMatch(/ctrl\+c/i);
            const afterTrace = readFileSync(tracePath, "utf8");
            expect(countMatches(afterTrace, /draft cleared reason=double_escape/g) - beforeDoubleEsc).toBe(expectedDoubleEscDelta);
            expect(afterTrace).not.toContain("draft cleared reason=ctrl_c");
            expect(countMatches(afterTrace, /ctrl_c_exit_hint_armed/g) - beforeCtrlCArmed).toBe(0);
          }

          sendHexNow(["05", "15"]);
          await active.waitForPane(
            (p) => hasEmptyComposer(p) && !p.includes("esc close"),
            WAIT_TIMEOUT_MS,
          );
        }
      }
      expect(gateway!.requests).toHaveLength(0);
      expectCleanRuntime(active);
    } catch (error) {
      const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8").trim() : "(missing)";
      throw new Error(
        `seed=0x${currentSeed.toString(16)} step=${currentStep} state=${currentDesc}\n` +
          `${error instanceof Error ? error.message : String(error)}\ntrace=${tracePath}\n${trace || "(empty)"}`,
        { cause: error },
      );
    }
  },
  TIMEOUT,
);

tmuxTest(
  "double Escape in ask_user_question freeform draft clears only the freeform draft and keeps the hidden composer draft",
  async () => {
    let releaseQuestion!: () => void;
    const questionReleased = new Promise<void>((resolve) => {
      releaseQuestion = resolve;
    });
    const dynamicGateway = startDynamicFakeGateway(
      async (body) => {
        if (body.includes('"ask_m20"')) return fakeGatewayFinalText("DONE_M20");
        await questionReleased;
        return fakeGatewayToolCall("ask_m20", "ask_user_question", {
          questions: [{ question: "PICK_ONE_M20", options: [{ label: "OptAlpha" }, { label: "OptBeta" }] }],
        });
      },
      {
        models: [{
          id: FAKE_GATEWAY_MODEL,
          type: "language",
          tags: ["tool-use"],
          context_window: 1_000_000,
          max_tokens: 16_000,
        }],
      },
    );
    const active = await startFx(false, 0, false, "input", undefined, {
      AI_GATEWAY_API_KEY: "fake-edit-contract-key",
      FX_GATEWAY_BASE_URL: dynamicGateway.baseUrl,
      FX_GATEWAY_CHAT_URL: dynamicGateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${dynamicGateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
    });
    const tracePath = join(root!, "trace.log");
    try {
      await active.sendText("trigger");
      const gotRequest = await waitUntil(() => dynamicGateway.requests.length >= 1, WAIT_TIMEOUT_MS);
      expect(gotRequest).toBe(true);
      await active.waitForPane((p) => !turnSettled(p) && hasEmptyComposer(p), WAIT_TIMEOUT_MS);

      await active.sendLiteralText("KEEP_THIS_DRAFT");
      await active.waitForPane((p) => lastComposerLine(p) === "┃ KEEP_THIS_DRAFT", WAIT_TIMEOUT_MS);

      releaseQuestion();
      await active.waitForText("PICK_ONE_M20", WAIT_TIMEOUT_MS);

      // Select the freeform row (Up from the first option wraps to it) and type `qdraft`.
      await active.sendKeys("Up");
      await active.sendLiteralText("qdraft");
      await active.waitForText("qdraft", WAIT_TIMEOUT_MS);

      // Replaying the 2nd Esc with cancel_pending=true clears only the freeform
      // draft (`escape_clear`) and leaves the hidden composer draft intact.
      await active.sendHexBytes(["1b", "1b", "78", "79"]);
      const paneAfter = await active.waitForPane(
        (p) => p.includes("xy") && !p.includes("qdraft"),
        WAIT_TIMEOUT_MS,
      );
      expect(paneAfter).toContain("xy");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("question draft discarded reason=escape_clear");
      expect(trace).not.toContain("draft cleared reason=double_escape");

      // Pre-existing decoder `:662` (`discarded = .before_byte` on 2nd Esc) latches
      // the dropped-input guard on decision surfaces; Right clears the guard, then
      // Enter submits `xy` so the finished turn reveals the intact hidden draft.
      await active.sendKeys("Right");
      await active.waitForPane((p) => !p.includes("Press an arrow key"), WAIT_TIMEOUT_MS);
      await active.sendKeys("Enter");
      const paneDone = await active.waitForPane(
        (p) => p.includes("DONE_M20") && lastComposerLine(p) === "┃ KEEP_THIS_DRAFT",
        WAIT_TIMEOUT_MS,
      );
      expect(lastComposerLine(paneDone)).toBe("┃ KEEP_THIS_DRAFT");
      expectCleanRuntime(active);
    } catch (error) {
      const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8").trim() : "(missing)";
      throw new Error(
        `${error instanceof Error ? error.message : String(error)}\ntrace=${tracePath}\n${trace || "(empty)"}`,
        { cause: error },
      );
    } finally {
      releaseQuestion();
      dynamicGateway.stop();
    }
  },
  TIMEOUT,
);

tmuxTest(
  "CRLF paste reaches Gateway as one logical newline",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, "CRLF_SENTINEL_A\r\nCRLF_SENTINEL_B");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("CRLF_SENTINEL_A\nCRLF_SENTINEL_B");
    expect(await active.captureFullScrollback()).not.toContain(SUFFIX_IGNORED_NOTICE);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "empty bracketed paste checks the clipboard and leaves the composer empty",
  async () => {
    const active = await startFx(true, 1, false, "input");

    await active.sendHexBytes([...PASTE_START, ...PASTE_END]);
    await waitForTraceOrExit(active, CLIPBOARD_CHECK_TRACE);
    // Input is handled in order, so the key that follows shows whether the
    // empty paste added anything before it.
    await active.sendLiteralText("x");
    const pane = await active.waitForPane(
      (pane) => /^\s*(?:┃|❯|>)\s+x\s*$/m.test(pane),
      TIMEOUT,
    );
    expect(pane).not.toContain(UNSUPPORTED_BYTES_NOTICE);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "empty bracketed paste under the model picker leaves the picker open",
  async () => {
    const active = await startFx(true, 1, false, "input");

    await active.sendText("/model");
    await active.waitForPane(
      (pane) => catalogMenuItemCount(pane.split("\n"), "Models") !== null && pane.includes("esc close"),
      TIMEOUT,
    );

    await active.sendHexBytes([...PASTE_START, ...PASTE_END]);
    await waitForTraceOrExit(active, MENU_BORROW_TRACE);
    const pane = await active.waitForPane((pane) => pane.includes("esc close"), TIMEOUT);
    expect(catalogMenuItemCount(pane.split("\n"), "Models")).not.toBeNull();
    expect(readFileSync(join(root!, "trace.log"), "utf8")).not.toContain(CLIPBOARD_CHECK_TRACE);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a composer paste whose end never comes ends after a second and keeps the draft",
  async () => {
    const active = await startFx(true, 1, false, "input");
    await active.sendLiteralText("keep");
    await active.waitForPane((pane) => composerContains(pane, "keep"), TIMEOUT);

    await active.sendHexBytes([...PASTE_START, ...textHex("hello")]);
    const pane = await active.waitForText(STALLED_PASTE_NOTICE, TIMEOUT);
    expect(pane).not.toContain("keephello");
    await waitForTraceOrExit(active, "composer paste dropped bytes=5 reason=stalled");
    // What the paste sends late is dropped until a second quiet stall.
    await waitForTraceOrExit(active, "composer paste late input dropped bytes=0 reason=stalled");

    // The keys after the stall are the person's again, and a new paste lands whole.
    await active.sendLiteralText("x");
    await active.waitForPane((pane) => composerContains(pane, "keepx"), TIMEOUT);
    await active.sendHexBytes([...PASTE_START, ...textHex(" world"), ...PASTE_END]);
    await active.waitForPane((pane) => composerContains(pane, "keepx world"), TIMEOUT);
    expect(gateway!.requests).toHaveLength(0);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

// fx can end while it drops what a stalled paste still sends. Its exit says
// how many bytes the drop took, never what they were (RULES D9).

/// Words that run fx under a wrapper that waits for it and then writes its
/// exit status to `exitPath`, so the file's arrival is fx's exit. With
/// `blockSighup`, the wrapper and fx start with SIGHUP blocked: fx sees its
/// terminal close first, as it often does when a window closes, and the
/// wrapper outlives the closed pane.
function exitRecordingLaunch(exitPath: string, blockSighup: boolean): string {
  const block = blockSighup ? "signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGHUP}); " : "";
  return `python3 -c 'import signal, subprocess, sys; ${block}status = subprocess.run(sys.argv[2:]).returncode; open(sys.argv[1], "w").write(str(status))' ${shellQuote(exitPath)}`;
}

/// Resolves once `ready` holds. It checks at once, on each change to `watched`,
/// and on a short polling fallback in case `fs.watch` misses a concurrent write
/// or create. After `timeoutMs` it fails with `label` and what `shown` holds
/// (`shownFileState`), or with what `ready` throws.
function watchUntil(watched: string, ready: () => boolean, label: string, shown: string, timeoutMs: number): Promise<void> {
  return new Promise((resolve, reject) => {
    let watcher: FSWatcher | undefined;
    let poll: ReturnType<typeof setInterval> | undefined;
    let deadline: ReturnType<typeof setTimeout> | undefined;
    const close = () => {
      openWaits.delete(close);
      clearInterval(poll);
      clearTimeout(deadline);
      watcher?.close();
    };
    openWaits.add(close);
    const succeed = () => {
      close();
      resolve();
    };
    const fail = (failure: unknown) => {
      close();
      reject(failure);
    };
    const check = () => {
      try {
        if (ready()) succeed();
      } catch (failure) {
        fail(failure);
      }
    };
    try {
      watcher = watch(watched, check);
    } catch (failure) {
      fail(failure);
      return;
    }
    // `fs.watch` can miss a write or create that races with watcher setup.
    poll = setInterval(check, 25);
    deadline = setTimeout(
      () => fail(new Error(`waited ${timeoutMs} ms for ${label}; ${shown} holds:\n${shownFileState(shown)}`)),
      timeoutMs,
    );
    check();
  });
}

/// Resolves once `path` exists.
function fileAppears(path: string, timeoutMs = WAIT_TIMEOUT_MS): Promise<void> {
  return watchUntil(dirname(path), () => existsSync(path), path, dirname(path), timeoutMs);
}

// Without a deadline of its own, an exit that never comes would hang until
// the test's timeout and name nothing.
test("fileAppears gives up at its deadline and names the file and what its folder holds", async () => {
  const folder = realpathSync(mkdtempSync(join(tmpdir(), "fx-file-appears-")));
  try {
    writeFileSync(join(folder, "other"), "line\n\x1b[0m");
    const status = join(folder, "status");
    const failure = await fileAppears(status, 50).then(
      () => null,
      (error: Error) => error,
    );
    expect(failure?.message.split("\n")).toEqual([
      `waited 50 ms for ${status}; ${folder} holds:`,
      `other (9 characters): ${JSON.stringify("line\n\x1b[0m")}`,
    ]);
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}, 5_000);

// A timer set now fires after every timer of the same length set before it,
// so once it fires, an earlier wait's deadline would have fired too.
function deadlinePassed(timeoutMs: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, timeoutMs));
}

// Its watch throws at once, before any deadline exists that could fire later.
test("fileAppears in a folder that does not exist fails at once with ENOENT and leaves no wait open", async () => {
  const folder = realpathSync(mkdtempSync(join(tmpdir(), "fx-file-appears-")));
  try {
    const failure = await fileAppears(join(folder, "missing", "status"), 20).then(
      () => null,
      (error: NodeJS.ErrnoException) => error,
    );
    expect(failure?.code).toBe("ENOENT");
    expect(openWaitCount()).toBe(0);
    await deadlinePassed(20);
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}, 5_000);

// A deadline left set after afterEach closes the watcher would fail the
// wait in the next test as an unhandled error.
test("closing the open waits stops a pending watchUntil's deadline too", async () => {
  const folder = realpathSync(mkdtempSync(join(tmpdir(), "fx-watch-until-")));
  try {
    let outcome = "pending";
    void watchUntil(folder, () => false, "nothing", folder, 20).then(
      () => {
        outcome = "resolved";
      },
      () => {
        outcome = "rejected";
      },
    );
    closeWaits();
    expect(openWaitCount()).toBe(0);
    await deadlinePassed(20);
    expect(outcome).toBe("pending");
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}, 5_000);

test("watchUntil fails with what ready throws and closes its watcher and deadline", async () => {
  const folder = realpathSync(mkdtempSync(join(tmpdir(), "fx-watch-until-")));
  try {
    const failure = await watchUntil(folder, () => {
      throw new Error("ready broke");
    }, "nothing", folder, 20).then(
      () => null,
      (error: Error) => error,
    );
    expect(failure?.message).toBe("ready broke");
    expect(openWaitCount()).toBe(0);

    let checks = 0;
    const later = watchUntil(folder, () => {
      checks += 1;
      if (checks > 1) throw new Error("ready broke on a change");
      return false;
    }, "nothing", folder, 2_000).then(
      () => null,
      (error: Error) => error,
    );
    writeFileSync(join(folder, "change"), "x");
    expect((await later)?.message).toBe("ready broke on a change");
    expect(openWaitCount()).toBe(0);
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}, 5_000);

test("watchUntil resolves through its polling fallback when no watch event arrives", async () => {
  const folder = realpathSync(mkdtempSync(join(tmpdir(), "fx-watch-poll-")));
  try {
    let done = false;
    const wait = watchUntil(folder, () => done, "polled flag", folder, 2_000);
    done = true;
    await wait;
    expect(openWaitCount()).toBe(0);
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}, 5_000);

// A hang-up while a turn runs ends fx at once, past its usual exit.
for (const quit of ["ctrl_c", "hang_up", "hang_up_mid_turn"] as const) {
  test.skipIf(!HAS_TMUX || !Bun.which("python3"))(
    `fx's exit by ${quit} traces the late rest of a stalled paste that it was dropping`,
    async () => {
      const exitDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-late-exit-")));
      const reply = quit === "hang_up_mid_turn" ? heldFakeGatewayFinalText() : undefined;
      try {
        const exitPath = join(exitDir, "status");
        const active = await startFx(true, 1, false, "input", undefined, {}, exitRecordingLaunch(exitPath, quit !== "ctrl_c"), reply);
        if (reply) {
          await active.sendText("start a turn");
          await waitForGatewayRequest();
        }
        await active.sendHexBytes([...PASTE_START, ...textHex("hello")]);
        await waitForTraceOrExit(active, "composer paste dropped bytes=5 reason=stalled");
        // The late rest, and the exit within a stall of it, so the drop goes on.
        await active.sendHexBytes(textHex("LATE"));
        const exited = fileAppears(exitPath);
        if (quit === "ctrl_c") {
          await active.sendHexBytes(["03"]);
          await active.sendHexBytes(["03"]);
        } else {
          active.killPane();
        }
        // fx has exited, so its trace is whole.
        await exited;
        const trace = readFileSync(join(root!, "trace.log"), "utf8");
        expect(trace).toContain("composer paste late input dropped bytes=4 reason=shutdown");
        expect(trace).not.toContain("LATE");
        expect(trace).not.toContain("late input dropped bytes=4 reason=stalled");
        expect(gateway!.requests).toHaveLength(reply ? 1 : 0);
      } finally {
        reply?.dispose();
        rmSync(exitDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
}

// A stalled paste's next block can come with its start marker cut across two
// reads, longer apart than the escape timeout but shorter than a stall. The
// block is the paste's, so none of it lands as typed keys.
tmuxTest(
  "the next block of a stalled paste, its start marker cut across two reads, types nothing",
  async () => {
    const active = await startFx(true, 1, false, "input");
    await active.sendLiteralText("keep");
    await active.waitForPane((pane) => composerContains(pane, "keep"), TIMEOUT);
    await active.sendHexBytes([...PASTE_START, ...textHex("hello")]);
    await waitForTraceOrExit(active, "composer paste dropped bytes=5 reason=stalled");

    await active.sendHexBytes([...textHex("tail1"), ...PASTE_END, ...PASTE_START.slice(0, 4)]);
    // The gap is the input: longer than the escape timeout, shorter than a stall.
    await Bun.sleep(200);
    await active.sendHexBytes([...PASTE_START.slice(4), ...textHex("SECRET_BLOCK2"), ...PASTE_END]);
    await waitForTraceOrExit(active, "composer paste late input dropped bytes=18 reason=late_end_marker");
    expect(readFileSync(join(root!, "trace.log"), "utf8")).not.toContain("SECRET");

    // The next key is the person's.
    await active.sendLiteralText("x");
    const pane = await active.waitForPane((pane) => composerContains(pane, "keepx"), TIMEOUT);
    expect(pane).not.toContain("SECRET");
    expect(gateway!.requests).toHaveLength(0);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a paste whose rest waits unread while fx is stopped lands whole and sends nothing",
  async () => {
    const active = await startFx(true, 1, false, "input");
    await active.sendLiteralText("pre ");
    await active.waitForPane((pane) => composerContains(pane, "pre"), TIMEOUT);

    await active.sendHexBytes([...PASTE_START, ...textHex("alpha")]);
    await waitForTraceOrExit(active, "paste begin owner=composer");
    // fx stops for longer than the stall time while the rest of the paste,
    // with a newline in it, waits in the terminal.
    const pid = active.processPid();
    process.kill(pid, "SIGSTOP");
    try {
      await active.sendHexBytes([...textHex("beta\ngamma"), ...PASTE_END]);
      await Bun.sleep(1_500);
    } finally {
      process.kill(pid, "SIGCONT");
    }

    await waitForTraceOrExit(active, "paste end owner=composer");
    await active.sendLiteralText("!");
    const pane = await active.waitForPane((pane) => pane.includes("gamma!"), TIMEOUT);
    expect(pane).not.toContain(STALLED_PASTE_NOTICE);
    expect(readFileSync(join(root!, "trace.log"), "utf8")).not.toContain("reason=stalled");
    expect(gateway!.requests).toHaveLength(0);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

const PASTE_ARRIVING_NOTICE = "Clipboard paste not added while another paste was arriving; paste again";

// tmux keeps fx's OSC 5522 read request, so the test types the terminal's
// paste event and its text reply into the pane, as kitty sends them.
tmuxTest(
  "a paste event's text that lands while a bracketed paste is still arriving leaves that paste whole and sends nothing to the model",
  async () => {
    const active = await startFx(true, 1, false, "input,clipboard");
    await active.sendHexBytes(hexBytes("\x1b]5522;type=read:status=OK:pw=c2VjcmV0MTIz\x1b\\"));
    await active.sendHexBytes(hexBytes(`\x1b]5522;type=read:status=DATA:mime=Lg==;${Buffer.from("text/plain").toString("base64")}\x1b\\`));
    await active.sendHexBytes(hexBytes("\x1b]5522;type=read:status=DONE\x1b\\"));
    await waitForTraceOrExit(active, "paste event outcome=paste_event");

    // The text reply and the start of a bracketed paste come in one read.
    await active.sendHexBytes(hexBytes(
      "\x1b]5522;type=read:status=OK\x1b\\" +
        `\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from("cliptext").toString("base64")}\x1b\\` +
        "\x1b]5522;type=read:status=DONE\x1b\\" +
        "\x1b[200~line1",
    ));
    await waitForTraceOrExit(active, "clipboard text reply outcome=text");
    // The rest of the paste, with a carriage return in it, in a later read.
    await active.sendHexBytes(hexBytes("line2\rline3\x1b[201~"));
    await waitForTraceOrExit(active, "paste end owner=composer");

    const pane = await active.waitForPane((pane) => pane.includes("line3"), TIMEOUT);
    expect(gateway!.requests).toHaveLength(0);
    expect(pane).toContain(PASTE_ARRIVING_NOTICE);
    expect(pane).toMatch(/line1line2\s*\n.*line3/);
    expect(pane).not.toContain("cliptext");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "bracketed paste of only dropped control bytes shows the unsupported notice without a clipboard check",
  async () => {
    const active = await startFx(true, 1, false, "input");

    await active.sendHexBytes([...PASTE_START, "01", "02", ...PASTE_END]);
    await waitForTraceOrExit(active, CONTROL_ONLY_PASTE_TRACE);
    const pane = await active.waitForText(UNSUPPORTED_BYTES_NOTICE, TIMEOUT);
    expect(hasEmptyComposer(pane)).toBe(true);
    expect(readFileSync(join(root!, "trace.log"), "utf8")).not.toContain(CLIPBOARD_CHECK_TRACE);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

// `/statusline` draws in the composer's place and takes no text, so a paste
// there is dropped with a notice and never reaches the draft behind it.
tmuxTest(
  "a bracketed paste while /statusline is open adds nothing to the composer behind it",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const payload = "PASTED_BEHIND_STATUSLINE";

    await active.sendText("/statusline");
    await active.waitForPane((pane) => pane.includes("Status line") && pane.includes("↑↓ navigate"), TIMEOUT);
    await pasteExact(active, payload);
    // The note shows for five seconds; the composer check below says more
    // when it never comes.
    const noticePane = await active
      .waitForPane((pane) => pane.includes(COMPACT_MENU_PASTE_NOTICE), 10_000)
      .catch(() => "");

    await active.sendKeys("Escape");
    await active.waitForPane((pane) => !pane.includes("↑↓ navigate"), TIMEOUT);
    // Input is handled in order, so the key that follows shows what the
    // composer held behind the menu.
    await active.sendLiteralText("Z");
    const typed = await active.waitForPane((pane) => composerContains(pane, "Z"), TIMEOUT);
    const composer = typed.split("\n").findLast((line) => line.startsWith("┃ ") && line.includes("Z"));
    expect(composer?.trimEnd()).toBe("┃ Z");
    expect(noticePane).toContain(COMPACT_MENU_PASTE_NOTICE);
    const trace = readFileSync(join(root!, "trace.log"), "utf8");
    expect(trace).toContain(`compact menu paste dropped bytes=${payload.length} reason=compact_menu_active`);
    expect(trace).not.toContain(payload);
    expect(gateway!.requests).toHaveLength(0);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

// A paste whose end marker is lost over `/statusline` ends after the stall,
// as any paste does, so Esc and typed keys are the person's again.
tmuxTest(
  "a bracketed paste whose end never comes over /statusline ends after a second and gives Esc and typed keys back",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const payload = "STALLED_BEHIND_STATUSLINE";

    await active.sendText("/statusline");
    await active.waitForPane((pane) => pane.includes("Status line") && pane.includes("↑↓ navigate"), TIMEOUT);
    await active.sendHexBytes([...PASTE_START, ...textHex(payload)]);
    await waitForTraceOrExit(active, `compact menu paste dropped bytes=${payload.length} reason=stalled`);
    const noticePane = await active.waitForPane((pane) => pane.includes(COMPACT_MENU_PASTE_NOTICE), TIMEOUT);
    expect(noticePane).toContain("↑↓ navigate");

    // Esc is a key even while what the paste sends late is dropped, and a
    // typed key is the person's once a second quiet stall ends that drop.
    await active.sendKeys("Escape");
    await active.waitForPane((pane) => !pane.includes("↑↓ navigate"), TIMEOUT);
    await waitForTraceOrExit(active, "compact menu paste late input dropped bytes=0 reason=stalled");
    await active.sendLiteralText("Z");
    const typed = await active.waitForPane((pane) => composerContains(pane, "Z"), TIMEOUT);
    const composer = typed.split("\n").findLast((line) => line.startsWith("┃ ") && line.includes("Z"));
    expect(composer?.trimEnd()).toBe("┃ Z");
    const trace = readFileSync(join(root!, "trace.log"), "utf8");
    expect(trace).not.toContain(payload);
    expect(gateway!.requests).toHaveLength(0);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+V pastes short clipboard text into the composer and submits it",
  async () => {
    const active = await startFx(true);
    setFakeClipboardText("CLIPBOARD_SHORT_TEXT");

    await active.sendHexBytes(["16"]);
    await active.waitForText("CLIPBOARD_SHORT_TEXT", TIMEOUT);
    // The read lands in a tick, and the box's draft file still keeps it
    // (`draft_saver.zig`).
    const draftsRoot = join(root!, "home", ".fx", "drafts");
    const draftText = () =>
      (existsSync(draftsRoot) ? readdirSync(draftsRoot) : [])
        .map((name) => join(draftsRoot, name, "draft.json"))
        .filter((path) => existsSync(path))
        .map((path) => JSON.parse(readFileSync(path, "utf8")).text)[0];
    const deadline = Date.now() + TIMEOUT;
    while (draftText() !== "CLIPBOARD_SHORT_TEXT" && Date.now() < deadline) await Bun.sleep(25);
    expect(draftText()).toBe("CLIPBOARD_SHORT_TEXT");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("CLIPBOARD_SHORT_TEXT");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

for (const menu of [
  { command: "/model", title: "Models", clipboard: "zz-no-model", count: 0 },
  { command: "/skills", title: "Skills", clipboard: "review", count: 1 },
]) {
  tmuxTest(
    `Ctrl+V pastes clipboard text into the ${menu.command} search`,
    async () => {
      const active = await startFx(true);
      await active.sendText(menu.command);
      await active.waitForPane(
        (pane) => catalogMenuItemCount(pane.split("\n"), menu.title) !== null && pane.includes("esc close"),
        TIMEOUT,
      );
      setFakeClipboardText(menu.clipboard);

      await active.sendHexBytes(["16"]);
      const pane = await active.waitForPane(
        (pane) => composerContains(pane, menu.clipboard) && catalogMenuItemCount(pane.split("\n"), menu.title) === menu.count,
        10_000,
      );
      expect(pane).not.toContain("[Image #");
      expectCleanRuntime(active);
    },
    TIMEOUT,
  );
}

for (const clipboard of [
  { name: "an image-only", fill: setFakeClipboardImageOnly },
  { name: "an empty", fill: () => setFakeClipboardText("") },
]) {
  tmuxTest(
    `Ctrl+V in the /model search with ${clipboard.name} clipboard says the search takes only text`,
    async () => {
      const active = await startFx(true);
      await active.sendText("/model");
      await active.waitForPane(
        (pane) => catalogMenuItemCount(pane.split("\n"), "Models") !== null && pane.includes("esc close"),
        TIMEOUT,
      );
      clipboard.fill();

      await active.sendHexBytes(["16"]);
      const pane = await active.waitForText(SEARCH_NO_TEXT_NOTICE, 10_000);
      expect(pane).not.toContain("No image or text found on clipboard");
      expect(catalogMenuItemCount(pane.split("\n"), "Models")).toBe(1);
      expect(hasEmptyComposer(pane)).toBe(true);
      expectCleanRuntime(active);
    },
    TIMEOUT,
  );
}

tmuxTest(
  "Ctrl+V filters escape bytes from clipboard text",
  async () => {
    const active = await startFx(true);
    setFakeClipboardText("a\x1b[31mb");

    await active.sendHexBytes(["16"]);
    await active.waitForText("a[31mb", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("a[31mb");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+V on an empty clipboard shows the no-text notice and leaves the composer empty",
  async () => {
    const active = await startFx(true);
    setFakeClipboardText("");

    await active.sendHexBytes(["16"]);
    const pane = await active.waitForText("No image or text found on clipboard", TIMEOUT);
    expect(hasEmptyComposer(pane)).toBe(true);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Cmd+C copies the selection while typing stays live, and a failed copy says so on the status line",
  async () => {
    const active = await startFx(false);
    await active.sendLiteralText("copy this line");
    await active.waitForText("copy this line", TIMEOUT);

    await active.sendHexBytes(CMD_A);
    holdFakeCopies();
    await active.sendHexBytes(CMD_C);
    expect(await waitUntil(() => fakeCopyStarts() === 1)).toBe(true);
    // The copy waits, and the composer still takes keys.
    await active.sendKeys("End");
    await active.sendLiteralText(" typed while copying");
    await active.waitForText("copy this line typed while copying", TIMEOUT);
    expect(existsSync(clipboardStatePath("copy-hold"))).toBe(true);
    expect(fakeCopies()).toBe("");
    releaseFakeCopies();
    expect(await waitUntil(() => fakeCopies() === "copy this line\n")).toBe(true);

    failFakeCopies(true);
    await active.sendHexBytes(CMD_A);
    await active.sendHexBytes(CMD_C);
    const pane = await active.waitForText("Failed to copy to clipboard.", TIMEOUT);
    expect(pane).toContain("copy this line typed while copying");
    expect(fakeCopyStarts()).toBe(2);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Cmd+X keeps the text when the selection changes during its copy or the copy fails, and cuts it otherwise",
  async () => {
    const active = await startFx(false);
    await active.sendLiteralText("cut this line");
    await active.waitForText("cut this line", TIMEOUT);

    // The person moves to the end and types while the copy runs: the cut
    // would delete text the key did not select, so the text stays.
    await active.sendHexBytes(CMD_A);
    holdFakeCopies();
    await active.sendHexBytes(CMD_X);
    expect(await waitUntil(() => fakeCopyStarts() === 1)).toBe(true);
    await active.sendKeys("End");
    await active.sendLiteralText("!");
    await active.waitForText("cut this line!", TIMEOUT);
    releaseFakeCopies();
    let pane = await active.waitForText("The composer changed during the copy, so the selection was not cut.", TIMEOUT);
    expect(pane).toContain("cut this line!");
    expect(fakeCopies()).toBe("cut this line\n");
    expect(await waitUntil(() => newSessionDraft() === "cut this line!")).toBe(true);

    failFakeCopies(true);
    await active.sendHexBytes(CMD_A);
    await active.sendHexBytes(CMD_X);
    pane = await active.waitForText("Failed to copy to clipboard, so the selection was not cut.", TIMEOUT);
    expect(pane).toContain("cut this line!");

    failFakeCopies(false);
    await active.sendHexBytes(CMD_A);
    await active.sendHexBytes(CMD_X);
    expect(await waitUntil(() => fakeCopies() === "cut this line\ncut this line!\n")).toBe(true);
    await active.waitForPane((current) => !current.includes("cut this line!"), TIMEOUT);
    // The cut lands in a tick, and the draft saver still sees it: the box is
    // empty, so the draft goes.
    expect(await waitUntil(() => newSessionDraft() === null)).toBe(true);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Cmd+X keeps the text when the full transcript opens during its copy",
  async () => {
    const active = await startFx(false);
    await active.sendLiteralText("cut under the transcript");
    await active.waitForText("cut under the transcript", TIMEOUT);

    await active.sendHexBytes(CMD_A);
    holdFakeCopies();
    await active.sendHexBytes(CMD_X);
    expect(await waitUntil(() => fakeCopyStarts() === 1)).toBe(true);
    // Ctrl+O hides the composer while the copy runs, so the person no
    // longer sees the text the cut would delete.
    await active.sendKeys("C-o");
    await active.waitForPane((current) => !current.includes("cut under the transcript"), TIMEOUT);
    releaseFakeCopies();
    expect(await waitUntil(() => fakeCopies() === "cut under the transcript\n")).toBe(true);

    await active.sendKeys("C-o");
    const pane = await active.waitForText("The composer changed during the copy, so the selection was not cut.", TIMEOUT);
    expect(pane).toContain("cut under the transcript");
    expect(await waitUntil(() => newSessionDraft() === "cut under the transcript")).toBe(true);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Cmd+X keeps the text when the full transcript opens and closes before its copy lands",
  async () => {
    const active = await startFx(false);
    await active.sendLiteralText("cut after transcript closes");
    await active.waitForText("cut after transcript closes", TIMEOUT);

    await active.sendHexBytes(CMD_A);
    holdFakeCopies();
    await active.sendHexBytes(CMD_X);
    expect(await waitUntil(() => fakeCopyStarts() === 1)).toBe(true);
    // Open and close the full transcript while the copy is still held, so the
    // composer is visible again before the copy lands.
    await active.sendKeys("C-o");
    await active.waitForPane((current) => !current.includes("cut after transcript closes"), TIMEOUT);
    await active.sendKeys("C-o");
    await active.waitForText("cut after transcript closes", TIMEOUT);
    releaseFakeCopies();
    expect(await waitUntil(() => fakeCopies() === "cut after transcript closes\n")).toBe(true);

    const pane = await active.waitForText("The composer changed during the copy, so the selection was not cut.", TIMEOUT);
    expect(pane).toContain("cut after transcript closes");
    expect(await waitUntil(() => newSessionDraft() === "cut after transcript closes")).toBe(true);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+V shows its own notice when the clipboard read fails",
  async () => {
    const active = await startFx(true);
    setFakeClipboardFailure();

    await active.sendHexBytes(["16"]);
    const pane = await active.waitForText("Couldn't read the clipboard text", TIMEOUT);
    expect(hasEmptyComposer(pane)).toBe(true);
    expect(pane).not.toContain("No image or text found on clipboard");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "embedded paste terminator cannot execute its same-epoch suffix",
  async () => {
    const active = await startFx(true, 1, false, "input,theme,resize,native_clear");
    await active.sendLiteralText("PRESERVED_DRAFT");

    await active.sendHexBytes([
      ...PASTE_START,
      ...PASTE_END,
      ...textHex("/version"),
      "0d",
      ...PASTE_END,
    ]);
    // "/version", "\r", and the terminal's real end marker all follow the
    // embedded one in the same delivery.
    await waitForTraceOrExit(
      active,
      "paste suffix dropped owner=composer bytes=15 reason=same_delivery_as_end_marker",
    );
    await active.waitForText(SUFFIX_IGNORED_NOTICE, TIMEOUT);
    expect(readFileSync(join(root!, "trace.log"), "utf8")).not.toContain(CLIPBOARD_CHECK_TRACE);

    expect(gateway?.requestCount()).toBe(0);
    const scrollback = await active.captureFullScrollback();
    expect(scrollback).not.toMatch(/[*✓!✗⊘i] version:/);
    expect(composerContains(scrollback, "/version")).toBe(false);
    await active.waitForText("PRESERVED_DRAFT", TIMEOUT);

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe("PRESERVED_DRAFT");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "active paste keeps a trailing escape sequence out of response parsers",
  async () => {
    const active = await startFx(true, 1, false, "input,theme,resize,native_clear");
    await active.sendLiteralText("ESCAPE_DRAFT");

    await active.sendHexBytes([
      ...PASTE_START,
      ...textHex("paste"),
      ...PASTE_END,
      "1b",
      "5b",
      ...PASTE_END,
    ]);
    await waitForTraceOrExit(
      active,
      "paste suffix dropped owner=composer bytes=8 reason=same_delivery_as_end_marker",
    );

    expect(gateway?.requestCount()).toBe(0);
    await active.waitForPane((pane) => composerContains(pane, "ESCAPE_DRAFTpaste"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe("ESCAPE_DRAFTpaste");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Enter in the same delivery as a paste keeps the paste and does not submit",
  async () => {
    const active = await startFx(true, 1, false, "input");
    await active.sendLiteralText("DRAFT ");

    await active.sendHexBytes([
      ...PASTE_START,
      ...textHex("PASTED_BODY"),
      ...PASTE_END,
      "0d",
    ]);
    await waitForTraceOrExit(active, "paste end owner=composer bytes=11");
    await waitForTraceOrExit(
      active,
      "paste suffix dropped owner=composer bytes=1 reason=same_delivery_as_end_marker",
    );
    await active.waitForText(SUFFIX_IGNORED_NOTICE, TIMEOUT);
    await active.waitForPane((pane) => composerContains(pane, "DRAFT PASTED_BODY"), TIMEOUT);
    expect(gateway?.requestCount()).toBe(0);

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe("DRAFT PASTED_BODY");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "keys typed in the same delivery as a paste are not added to the draft",
  async () => {
    const active = await startFx(true, 1, false, "input");

    await active.sendHexBytes([
      ...PASTE_START,
      ...textHex("PASTED_BODY"),
      ...PASTE_END,
      ...textHex("TYPED"),
    ]);
    await waitForTraceOrExit(
      active,
      "paste suffix dropped owner=composer bytes=5 reason=same_delivery_as_end_marker",
    );
    await active.waitForText(SUFFIX_IGNORED_NOTICE, TIMEOUT);
    await active.waitForPane((pane) => composerContains(pane, "PASTED_BODY"), TIMEOUT);
    expect(composerContains(await active.capturePane(), "TYPED")).toBe(false);

    // Keys typed after the paste has been read are ordinary input again.
    await active.sendLiteralText(" AFTER");
    await active.waitForPane((pane) => composerContains(pane, "PASTED_BODY AFTER"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe("PASTED_BODY AFTER");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a large paste with Enter pressed right behind it stays in the draft",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const lines = Array.from(
      { length: 400 },
      (_, index) => `log line ${String(index).padStart(5, "0")} GET /assets/chunk.js 200 340ms`,
    );
    const body = lines.join("\n");
    await active.sendLiteralText("is there a download optimization to make? ");

    pasteThenKey(active, body, "Enter");
    await waitForTraceOrExit(active, `paste end owner=composer bytes=${body.length}`);
    await waitForTraceOrExit(
      active,
      "paste suffix dropped owner=composer bytes=1 reason=same_delivery_as_end_marker",
    );
    await active.waitForText(SUFFIX_IGNORED_NOTICE, TIMEOUT);
    await active.waitForPane(
      (pane) =>
        composerContains(pane, "is there a download optimization to make?") &&
        composerContains(pane, "[Pasted text #1, 400 lines]"),
      TIMEOUT,
    );
    expect(gateway?.requestCount()).toBe(0);

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe(`is there a download optimization to make? ${body}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a large paste that the terminal sends as back-to-back blocks stays one paste",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const lines = Array.from(
      { length: 400 },
      (_, index) =>
        `{"imageOffset":${37760464 + index},"symbol":"ChromeWebAppShortcutCopierMain","imageIndex":1},`,
    );
    const body = lines.join("\n");
    const cut = Math.floor(body.length / 2);
    // iTerm2, VS Code's terminal and Neovim's :terminal send one large paste
    // as several bracketed blocks with nothing between them.
    writeRawBytes(
      active,
      `\x1b[200~${body.slice(0, cut)}\x1b[201~\x1b[200~${body.slice(cut)}\x1b[201~`,
    );
    await waitForTraceOrExit(active, "paste end owner=composer");
    const trace = readFileSync(join(root!, "trace.log"), "utf8");
    expect(trace).toContain(`paste end owner=composer bytes=${body.length}`);
    expect(trace).not.toContain("paste suffix dropped");

    await active.waitForPane((pane) => composerContains(pane, "[Pasted text #1, 400 lines]"), TIMEOUT);
    const pane = await active.capturePane();
    expect(pane).not.toContain(SUFFIX_IGNORED_NOTICE);
    expect(pane).not.toContain("[Pasted text #2");
    expect(gateway?.requestCount()).toBe(0);

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe(body);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a paste whose next block's start marker is split across two reads stays one paste",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const lines = Array.from({ length: 400 }, (_, index) => `split block line ${String(index).padStart(5, "0")}`);
    const body = lines.join("\n");
    const cut = Math.floor(body.length / 2);
    writeRawBytes(active, `\x1b[200~${body.slice(0, cut)}\x1b[201~\x1b[2`);
    // fx reads everything that waits, so the rest is a later read.
    await Bun.sleep(300);
    writeRawBytes(active, `00~${body.slice(cut)}\x1b[201~`);
    await waitForTraceOrExit(active, "paste end owner=composer");
    const trace = readFileSync(join(root!, "trace.log"), "utf8");
    expect(trace).toContain(`paste end owner=composer bytes=${body.length}`);
    expect(trace).not.toContain("paste suffix dropped");

    await active.waitForPane((pane) => composerContains(pane, "[Pasted text #1, 400 lines]"), TIMEOUT);
    const pane = await active.capturePane();
    expect(pane).not.toContain(SUFFIX_IGNORED_NOTICE);
    expect(composerContains(pane, "00~")).toBe(false);

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe(body);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Esc in the same read as a finished paste keeps the paste",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const lines = Array.from({ length: 400 }, (_, index) => `esc after paste line ${String(index).padStart(5, "0")}`);
    const body = lines.join("\n");
    // An Esc could begin the start marker of a next block, so fx waits for
    // more bytes; none come.
    writeRawBytes(active, `\x1b[200~${body}\x1b[201~\x1b`);
    const tracePath = join(root!, "trace.log");
    const settled = /paste suffix dropped|reason=stalled/;
    const started = Date.now();
    while (!settled.test(readFileSync(tracePath, "utf8")) && Date.now() - started < TIMEOUT) {
      await Bun.sleep(25);
    }
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain(`paste end owner=composer bytes=${body.length}`);
    expect(trace).toContain("paste suffix dropped owner=composer bytes=1 reason=same_delivery_as_end_marker");
    expect(trace).not.toContain("reason=stalled");

    await active.waitForText(SUFFIX_IGNORED_NOTICE, TIMEOUT);
    await active.waitForPane((pane) => composerContains(pane, "[Pasted text #1, 400 lines]"), TIMEOUT);
    expect(await active.capturePane()).not.toContain("The paste stopped before it finished");

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe(body);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "direct multiline paste reaches Gateway with boundary whitespace intact",
  async () => {
    const active = await startFx(true);
    const exact = "    if True:\n        print(\"x\")\n";

    await pasteExact(active, exact);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(exact);
    const submitted = (await active.captureFullScrollback())
      .split("\n")
      .find((line) => line.includes("if True:"));
    expect(submitted).toContain("┃     if True:");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "tiny clipped composer exposes hidden rows and preserves the submitted draft",
  async () => {
    const active = await startFx(true);
    const visibleDraft = "GROUP_I_HIDDEN_ROW\nGROUP_I_CURSOR_ROW";
    const exact = `${visibleDraft}\n`;
    await active.resizeWindow(40, 8, 500);

    await pasteExact(active, visibleDraft);
    let pane = await active.waitForPane(
      (value) => value.includes("↑") && value.includes("GROUP_I_CURSOR_ROW"),
      TIMEOUT,
    );
    expect(pane).not.toContain("GROUP_I_HIDDEN_ROW");

    await pasteExact(active, "\n");
    pane = await active.waitForPane(
      (value) => value.includes("↑") && !value.includes("GROUP_I_CURSOR_ROW"),
      TIMEOUT,
    );
    expect(pane).not.toContain("GROUP_I_HIDDEN_ROW");

    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe(exact);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "absolute non-image path at prompt start reaches Gateway",
  async () => {
    const active = await startFx(true);
    const path = realpathSync(join(root!, "workspace", "target.txt"));
    const prompt = `${path} please inspect`;

    await active.sendLiteralText(prompt);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(prompt);
    expect(await active.captureFullScrollback()).not.toContain(
      "Unknown command",
    );
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed prompt above the old 4 KiB limit reaches Gateway byte-for-byte",
  async () => {
    const active = await startFx(true);
    const prompt = `BEGIN-${"x".repeat(8192)}-END`;

    await waitForModelRequest();
    await active.sendLiteralText(prompt);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(prompt);
    expect(gateway!.modelRequests).toHaveLength(1);
    expect(JSON.parse(gateway!.requests[0]!.body)).toMatchObject({
      maxOutputTokens: 64_000,
    });
    expect(await active.captureFullScrollback()).not.toContain(
      "local prompt safety limit",
    );
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "multi-megabyte bracketed paste survives edits and resize byte-for-byte",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const prompt = `PASTE-BEGIN-${"x".repeat(4 * 1024 * 1024 + 1)}-PASTE-END`;

    await waitForModelRequest();
    await active.pasteText(prompt);
    await waitForTraceOrExit(active, "paste end owner=composer");
    await active.sendKeys("Home");
    await active.sendLiteralText("HEAD-EDIT-");
    await active.sendKeys("End");
    await active.sendLiteralText("-TAIL-EDIT");
    await active.resizeWindow(42, 16);
    await active.resizeWindow(112, 32);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(`HEAD-EDIT-${prompt}-TAIL-EDIT`);
    expect(gateway!.modelRequests).toHaveLength(1);
    expect(JSON.parse(gateway!.requests[0]!.body)).toMatchObject({
      maxOutputTokens: 64_000,
    });
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "expanded paste accepts the exact composer byte limit",
  async () => {
    const active = await startFx(true, 1, false, "input");
    const rune = "🧪";
    const runeBytes = Buffer.byteLength(rune);
    const firstPasteBytes = COMPOSER_BYTE_LIMIT / 2 - runeBytes;
    const secondPasteBytes = COMPOSER_BYTE_LIMIT - firstPasteBytes;
    const firstPaste = rune.repeat(firstPasteBytes / runeBytes);
    const secondPaste = rune.repeat(secondPasteBytes / runeBytes);
    const prompt = firstPaste + secondPaste;
    expect(Buffer.byteLength(prompt)).toBe(COMPOSER_BYTE_LIMIT);

    await waitForModelRequest();
    await active.pasteText(firstPaste);
    await waitForTraceOrExit(
      active,
      `paste end owner=composer bytes=${firstPasteBytes}`,
      COMPOSER_LIMIT_PASTE_TIMEOUT,
    );
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.pasteText(secondPaste);
    await waitForTraceOrExit(
      active,
      `paste end owner=composer bytes=${secondPasteBytes}`,
      COMPOSER_LIMIT_PASTE_TIMEOUT,
    );
    await active.waitForText("[Pasted text #2, 1 line]", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequestWithin(COMPOSER_LIMIT_PASTE_TIMEOUT);

    expect(finalUserText()).toBe(prompt);
    expect(await active.captureFullScrollback()).not.toContain(
      "local prompt safety limit",
    );
    expectCleanRuntime(active);
  },
  COMPOSER_LIMIT_PASTE_TIMEOUT * 2,
);

tmuxTest(
  "expanded paste rejects one byte over the composer limit and recovers",
  async () => {
    const active = await startFx(true);

    await waitForModelRequest();
    await active.pasteText("x".repeat(COMPOSER_BYTE_LIMIT + 1));
    await active.waitForText("local prompt safety limit", TIMEOUT);
    expect(gateway!.requestCount()).toBe(0);

    await active.sendLiteralText("RECOVERY_PROMPT");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("RECOVERY_PROMPT");
    expectCleanRuntime(active);
  },
  TIMEOUT * 2,
);

tmuxTest(
  "long paste submitted at a full bottom edge leaves no preview fragment in scrollback",
  async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-paste-submit-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
    stderrPath = join(root, "stderr.log");
    writeFileSync(stderrPath, "");

    // The first answer overflows the viewport so its summary sits mid-line at
    // the band bottom; the submitted card is taller than the screen.
    const filler = Array.from(
      { length: 240 },
      (_, index) => `FILLER_ANSWER_LINE_${String(index).padStart(3, "0")}`,
    ).join("\n");
    const dynamicGateway = startDynamicFakeGateway((body) => {
      writeFileSync(join(root!, `request-${dynamicGateway.requests.length}.json`), body);
      return fakeGatewayFinalText(
        dynamicGateway.requests.length === 1 ? filler : "SECOND_ANSWER_OK",
      );
    });
    const pasteLines = ["# Pending card probe", ""];
    for (let index = 1; index <= 380; index++) {
      pasteLines.push(`- probe line ${String(index).padStart(3, "0")}`);
    }
    pasteLines.push("", "- PENDING_PROBE_LAST_LINE");

    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: workspace,
      width: 168,
      height: 75,
      isolated: true,
      remainOnExit: true,
      minimumHistoryLines: 20_000,
      stderrPath,
      env: {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-paste-submit-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_E2E_DISABLE_DOTENV: "1",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: dynamicGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: dynamicGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: dynamicGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${dynamicGateway.baseUrl}/coding-agent/v1/models`,
      },
    });
    try {
      await session.waitForStableComposer(20_000);
      await session.sendText("Fill the screen.");
      await session.waitForText("FILLER_ANSWER_LINE_239", TIMEOUT);
      await session.waitForStableComposer(20_000);
      const beforeSubmit = await session.captureFullScrollback();
      const priorSummary = beforeSubmit
        .split("\n")
        .find((line) => line.includes("↑") && line.includes("↓") && line.includes("("))
        ?.trim();
      expect(priorSummary).toBeTruthy();

      await session.pasteText(pasteLines.join("\n"));
      await session.waitForText("Pasted text", 15_000);
      await session.sendKeys("Enter");
      await session.waitForText("SECOND_ANSWER_OK", TIMEOUT);
      await session.waitForStableComposer(20_000);
      const after = await session.captureFullScrollback();

      const cardTailCandidates = after
        .split("\n")
        .filter((line) => line.trim().startsWith("┃ - PEND"));
      expect(
        cardTailCandidates.filter(
          (line) => line.trim() === "┃ - PENDING_PROBE_LAST_LINE",
        ),
      ).toHaveLength(1);
      expect(
        cardTailCandidates.filter(
          (line) => line.trim() !== "┃ - PENDING_PROBE_LAST_LINE",
        ),
      ).toHaveLength(0);
      expect(
        after.split("\n").filter((line) => line.trim() === priorSummary),
      ).toHaveLength(1);
      expect(dynamicGateway.requests).toHaveLength(2);
      expectCleanRuntime(session);
    } finally {
      dynamicGateway.stop();
    }
  },
  TIMEOUT * 2,
);

tmuxTest(
  "terminal characters stay atomic and Ctrl+K joins at EOL",
  async () => {
    const active = await startFx(false);

    await active.sendLiteralText("A🇺🇸B");
    await active.sendKeys("Left BSpace");
    let pane = await active.waitForPane((value) => value.includes("AB"), TIMEOUT);
    expect(pane).not.toContain("🇺");
    expect(pane).not.toContain("🇸");

    await active.sendKeys("End C-u");
    await pasteExact(active, "alpha\nbeta\ngamma");
    await active.sendKeys("Up");
    await active.sendHexBytes(["0b"]);
    pane = await active.waitForPane(
      (value) => value.includes("alpha") && value.includes("betagamma"),
      TIMEOUT,
    );
    expect(pane).toContain("betagamma");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Home End and control aliases stay on the current logical line",
  async () => {
    const active = await startFx(true, 2);

    await pasteExact(active, "FIRST\nSECOND\nTHIRD");
    await active.sendKeys("Up Home");
    await active.sendLiteralText("HOME_");
    await active.sendKeys("End");
    await active.sendLiteralText("_END");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText(0)).toBe("FIRST\nHOME_SECOND_END\nTHIRD");

    await waitForCompletedTurn(active, 1);
    await pasteExact(active, "ONE\nTWO\nTHREE");
    await active.sendKeys("Up");
    await active.sendHexBytes(["01"]);
    await active.sendLiteralText("CTRLA_");
    await active.sendHexBytes(["05"]);
    await active.sendLiteralText("_CTRLE");
    await active.sendKeys("Enter");
    await waitForGatewayRequest(2);

    expect(finalUserText(1)).toBe("ONE\nCTRLA_TWO_CTRLE\nTHREE");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "oversized paste edits occur outside the registered placeholder",
  async () => {
    const active = await startFx(true);
    const pasted = "P".repeat(1001);

    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendKeys("Left");
    await active.sendLiteralText("EDIT_SENTINEL");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(`EDIT_SENTINEL${pasted}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "vertical movement stays outside an oversized paste placeholder",
  async () => {
    const active = await startFx(true);
    const pasted = "V".repeat(1001);

    await pasteExact(active, "x\n");
    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendKeys("Up Left Right Down");
    await active.sendLiteralText("VERTICAL_SENTINEL");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(`x\nVERTICAL_SENTINEL${pasted}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+U and Ctrl+Y preserve oversized paste backing text",
  async () => {
    const active = await startFx(true);
    const pasted = "Y".repeat(1001);

    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendHexBytes(["15"]);
    await active.sendHexBytes(["19"]);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(pasted);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+U and repeated Ctrl+Y restore image attachments with fresh ids",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendHexBytes(["15"]);
    await active.sendHexBytes(["19", "19"]);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #2] [Image #3] ");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(2);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+K and Ctrl+Y restore an image attachment",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendKeys("Home");
    await active.sendHexBytes(["0b", "19"]);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #2] ");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+U and Ctrl+Y preserve the selected duplicate skill source",
  async () => {
    const active = await startFx(true, 1, true);

    await selectReviewSkill(active, true);
    await active.sendLiteralText("inspect");
    await active.sendHexBytes(["15", "19"]);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("$review inspect");
    const prompt = gatewayPromptText();
    expect(prompt).toContain(WORKSPACE_REVIEW_BODY);
    expect(prompt).not.toContain(MANAGED_REVIEW_BODY);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "history recall keeps an oversized paste compact and editable",
  async () => {
    const active = await startFx(true, 2);
    const pasted = "H".repeat(4138);

    await pasteExact(active, pasted);
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    await active.waitForPane(
      (pane) =>
        pane.includes("edit contract complete") &&
        pane.includes("┃") &&
        turnSettled(pane),
      TIMEOUT,
    );

    await active.sendKeys("Up");
    await active.waitForText("[Pasted text #1, 1 line]", TIMEOUT);
    await active.sendLiteralText(" EDIT_SHOULD_APPEAR");
    await active.waitForText("EDIT_SHOULD_APPEAR", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest(2);

    expect(finalUserText(1)).toBe(`${pasted} EDIT_SHOULD_APPEAR`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "history recall resubmits a real image under a fresh id",
  async () => {
    const active = await startFx(true, 2);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendLiteralText(" describe history image");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    await active.waitForPane(
      (pane) =>
        pane.includes("edit contract complete") &&
        pane.includes("┃") &&
        turnSettled(pane),
      TIMEOUT,
    );

    await active.sendKeys("Up");
    await active.waitForText("[Image 2]", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest(2);

    expect(finalUserText(0)).toBe("[Image #1] describe history image");
    expect(finalUserText(1)).toBe("[Image #2] describe history image");
    expect(userParts(0).filter((part) => part.type === "file")).toHaveLength(1);
    expect(userParts(1).filter((part) => part.type === "file")).toHaveLength(1);
    // Each turn names the session copy of its image, not the pasted path.
    const savedPaths = [0, 1].map((requestIndex) => {
      const note = imageLocationNotes(requestIndex).match(
        /^\[Image #(\d+) \(image\/png\) is saved at ("(?:[^"\\]|\\.)*")\.\]\n$/,
      );
      expect(note).not.toBeNull();
      expect(note![1]).toBe(String(requestIndex + 1));
      expect(gateway!.requests[requestIndex]!.body).not.toContain(fixtureImagePath!);
      const saved = JSON.parse(note![2]!) as string;
      expect(saved.startsWith(join(root!, "home", ".fx", "sessions"))).toBe(true);
      expect(readFileSync(saved)).toEqual(readFileSync(fixtureImagePath!));
      return saved;
    });
    // The session keeps those bytes once, as the blob named by their hash.
    expect(savedPaths[1]).toBe(savedPaths[0]);
    expect(savedPaths[0]!.startsWith(join(root!, "home", ".fx", "sessions", "v2"))).toBe(true);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

for (
  const scenario of [
    {
      name: "corrupt",
      damage(path: string) {
        writeFileSync(path, Buffer.from("corrupt history snapshot"));
      },
    },
    {
      name: "deleted",
      damage(path: string) {
        rmSync(path, { force: true });
      },
    },
  ]
) {
  tmuxTest(
    `history recall keeps its image when the captured file is ${scenario.name}`,
    async () => {
      const before = new Set(imageSnapshotDirs());
      const active = await startFx(true, 1, false, "prompt_history");

      await pasteExact(active, fixtureImagePath!);
      await active.waitForText("[Image 1]", TIMEOUT);
      await active.sendLiteralText(" remember image");
      await active.sendKeys("Enter");
      await waitForGatewayRequest();
      await active.waitForPane(
        (pane) =>
          pane.includes("edit contract complete") &&
          pane.includes("┃") &&
          turnSettled(pane),
        TIMEOUT,
      );

      // The recalled image carries its bytes, checked against its digest, so
      // the file fx captured it into is never read again (D84).
      scenario.damage(historyImageSnapshotPath(before));
      // The sent prompt stays in the transcript with the composer's bar, so
      // only the composer's own row shows the recall, with the image under
      // a fresh id.
      const recalled = (pane: string) => lastComposerLine(pane) === "┃ [Image 2] remember image";
      expect(recalled(await active.capturePane())).toBe(false);
      await active.sendKeys("Up");
      await active.waitForPane(recalled, TIMEOUT);

      expect(active.isAlive()).toBe(true);
      expect(readFileSync(stderrPath!, "utf8")).toBe("");
      expect(readFileSync(join(root!, "trace.log"), "utf8")).not.toContain("event=recall_rejected");
    },
    TIMEOUT,
  );
}

tmuxTest(
  "history recall preserves duplicate skill provenance without showing it",
  async () => {
    const active = await startFx(true, 2, true);

    await selectReviewSkill(active, true);
    await active.waitForPane(
      (pane) =>
        composerContains(pane, "review") &&
        !composerContains(pane, "review · Workspace .fx"),
      TIMEOUT,
    );
    await active.sendLiteralText("history skill");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();
    await active.waitForPane(
      (pane) =>
        pane.includes("edit contract complete") &&
        pane.includes("┃") &&
        turnSettled(pane),
      TIMEOUT,
    );

    // The sent prompt stays in the transcript with the composer's bar, so
    // only the composer's own row shows the recall.
    const recalled = (pane: string) =>
      lastComposerLine(pane) === "┃ review history skill" && !composerContains(pane, "review · Workspace .fx");
    expect(recalled(await active.capturePane())).toBe(false);
    await active.sendKeys("Up");
    await active.waitForPane(recalled, TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest(2);

    expect(finalUserText(1)).toBe("$review history skill");
    const prompt = gatewayPromptText(1);
    expect(prompt).toContain(WORKSPACE_REVIEW_BODY);
    expect(prompt).not.toContain(MANAGED_REVIEW_BODY);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed space claims a skill separator before forward deletion",
  async () => {
    const active = await startFx(true);

    await selectReviewSkill(active);
    await active.sendLiteralText(" ");
    await active.sendKeys("Home");
    await active.sendHexBytes(["04"]);
    await active.sendLiteralText("KEPT_SPACE");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("KEPT_SPACE ");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

/// fx's writes, once they hold the sent message's row, which shows each
/// control as text and comes after every draw of the draft. fx records a
/// write after the terminal takes it, so the tape can lag the screen; the
/// checks for controls read these bytes, which cover every draw so far.
async function writtenBytesHoldingSentMessage(tape: string): Promise<Buffer> {
  return writtenBytesHolding(tape, "the sent message's row", (bytes) =>
    bytes.includes("pre\\u{0085}post\\u{009b}31m o"), TIMEOUT);
}

tmuxTest(
  "pasted C1 controls never reach the terminal and still reach the model",
  async () => {
    let tape = "";
    const active = await startFx(true, 1, false, undefined, (dir) => (tape = join(dir, "composer.fxtape")));
    const pasted = "pre\u0085post\u009b31m o\u0080k";

    await pasteExact(active, pasted);
    await active.waitForPane((pane) => composerContains(pane, "prepost31m ok"), TIMEOUT);
    await active.sendLiteralText("X");
    await active.waitForPane((pane) => composerContains(pane, "prepost31m okX"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(`${pasted}X`);
    const written = await writtenBytesHoldingSentMessage(tape);
    expect(written.includes(Buffer.from("prepost31m ok"))).toBe(true);
    for (const control of ["\u0085", "\u009b", "\u0080"]) {
      expect(written.includes(Buffer.from(control, "utf8"))).toBe(false);
    }
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed C1 controls never reach the terminal and still reach the model",
  async () => {
    let tape = "";
    const active = await startFx(true, 1, false, undefined, (dir) => (tape = join(dir, "composer.fxtape")));
    const typed = "pre\u0085post\u009b31m ok";

    // One key at a time, as a person types, so no key reaches fx as a paste.
    for (const key of Array.from(typed)) await active.sendLiteralText(key);
    await active.waitForPane((pane) => composerContains(pane, "prepost31m ok"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(typed);
    const written = await writtenBytesHoldingSentMessage(tape);
    expect(written.includes(Buffer.from("prepost31m ok"))).toBe(true);
    for (const control of ["\u0085", "\u009b"]) {
      expect(written.includes(Buffer.from(control, "utf8"))).toBe(false);
    }
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed paste lookalikes remain literal",
  async () => {
    const active = await startFx(true);
    const pasted = "L".repeat(1001);
    const lookalike = "[Pasted text #1, 999 lines]";

    await pasteExact(active, pasted);
    await active.sendLiteralText(` duplicate ${lookalike}`);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe(`${pasted} duplicate ${lookalike}`);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "image paths keep sentence punctuation and submit a file",
  async () => {
    const active = await startFx(true);

    await active.sendLiteralText("inspect i.png,");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("inspect [Image #1],");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "typed image lookalikes do not alias registered attachments",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendLiteralText(" duplicate [Image #1]");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #2] duplicate [Image #1]");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a pasted image placeholder keeps one space before the text typed after it",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendLiteralText("a");
    await active.waitForPane((pane) => composerContains(pane, "[Image 1] a"), TIMEOUT);
    // A space the person types after it is the one fx added, not a second one.
    await active.sendKeys("BSpace");
    await active.sendLiteralText(" ");
    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 2]", TIMEOUT);
    await active.sendLiteralText(" ");
    for (const key of Array.from("look")) await active.sendLiteralText(key);
    await active.waitForPane((pane) => composerContains(pane, "[Image 1] [Image 2] look"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #1] [Image #2] look");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(2);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a second image path pasted with a leading space after an image keeps both images",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await pasteExact(active, ` ${fixtureImagePath!}`);
    await active.waitForPane((pane) => composerContains(pane, "[Image 1] [Image 2]"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #1] [Image #2] ");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(2);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "a paste of two spaces after an image keeps the second space",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await pasteExact(active, "  ");
    for (const key of Array.from("end")) await active.sendLiteralText(key);
    await active.waitForPane((pane) => composerContains(pane, "end"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #1]  end");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Backspace after a pasted space removes only the space and keeps the image",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, fixtureImagePath!);
    await active.waitForText("[Image 1]", TIMEOUT);
    await pasteExact(active, " ");
    await active.sendKeys("BSpace");
    await active.sendLiteralText("x");
    await active.waitForPane((pane) => composerContains(pane, "x"), TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #1]x");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "Alt+D keeps the space and the registered image after the word",
  async () => {
    const active = await startFx(true);

    await pasteExact(active, `HEAD ${fixtureImagePath!} TAIL`);
    await active.waitForText("[Image 1]", TIMEOUT);
    await active.sendKeys("Home");
    await active.sendHexBytes(["1b", "64"]);
    await active.sendLiteralText("X");
    await active.sendKeys("Enter");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("X [Image #1] TAIL");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

tmuxTest(
  "skill entities survive file completion and stay atomic under word edits",
  async () => {
    const active = await startFx(true, 4);

    await selectReviewSkill(active);
    expect(await active.capturePane()).not.toContain("review ·");
    await active.sendLiteralText("@ta");
    await active.waitForText("target.txt", TIMEOUT);
    await active.sendKeys("Enter");
    await active.waitForText("@target.txt", TIMEOUT);
    await active.sendKeys("Enter");
    await waitForGatewayRequest(1);
    expect(finalUserText(0)).toBe("$review @target.txt ");

    await waitForCompletedTurn(active, 1);
    await selectReviewSkill(active);
    await active.sendLiteralText("hello");
    await active.sendHexBytes(["1b", "62", "1b", "62"]);
    await active.sendLiteralText("X");
    await active.sendKeys("Enter");
    await waitForGatewayRequest(2);
    expect(finalUserText(1)).toBe("X$review hello");

    await waitForCompletedTurn(active, 2);
    await selectReviewSkill(active);
    await active.sendHexBytes(["1b", "7f"]);
    await active.sendLiteralText("ALT_BACKSPACE_OK");
    await active.sendKeys("Enter");
    await waitForGatewayRequest(3);
    expect(finalUserText(2)).toBe("ALT_BACKSPACE_OK");

    await waitForCompletedTurn(active, 3);
    await selectReviewSkill(active);
    await active.sendKeys("Home");
    await active.sendHexBytes(["04"]);
    await active.sendLiteralText("DELETE_OK");
    await active.sendKeys("Enter");
    await waitForGatewayRequest(4);
    expect(finalUserText(3)).toBe("DELETE_OK");
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

const ONE_PIXEL_PNG_BASE64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const CLIPBOARD_IMAGE_REQUEST = "\x1b[?5522$p\x1b]5522;type=read;aW1hZ2UvcG5n\x1b\\";

let ptyOutput = "";
// Called by the pty's data handler when fx writes more output.
let onPtyOutput: (() => void) | null = null;

function visibleText(output: string): string {
  return output
    .replace(/\x1b\][^\x07\x1b]*(\x07|\x1b\\)/g, "")
    .replace(/\x1b\[[0-9;?<>=]*[ -\/]*[@-~]/g, "")
    // Every other ECMA-35 escape, such as ESC 7 or ESC ( B.
    .replace(/\x1b[ -\/]*[0-~]/g, "");
}

test("visibleText leaves no byte of ESC 7 or ESC ( B", () => {
  expect(visibleText("pa01\x1b7pa02\x1b(Bpa03\x1b]0;title\x07pa04")).toBe("pa01pa02pa03pa04");
});

// Waits on fx's output, not on a clock: each check runs when fx writes more.
async function waitForOutput(
  check: () => boolean,
  label: string,
  timeoutMs = WAIT_TIMEOUT_MS,
  fxExited: Promise<unknown> = ptyFx!.exited,
): Promise<void> {
  const exited = fxExited.then(() => `fx exited while waiting for ${label}`);
  let deadline: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<string>((resolve) => {
    deadline = setTimeout(() => resolve(waitForOutputTimeout(label, timeoutMs)), timeoutMs);
  });
  try {
    while (!check()) {
      const reason = await Promise.race([
        new Promise<null>((resolve) => {
          onPtyOutput = () => resolve(null);
        }),
        exited,
        expired,
      ]);
      if (reason) throw new Error(reason);
    }
  } finally {
    clearTimeout(deadline);
  }
}

/** Why `waitForOutput` gave up: what it waited for, and the end of fx's output, escaped. */
function waitForOutputTimeout(label: string, timeoutMs: number): string {
  return [
    `waited ${timeoutMs} ms for ${label}; fx wrote ${ptyOutput.length} bytes`,
    `last 2000 bytes of output: ${JSON.stringify(ptyOutput.slice(-2000))}`,
  ].join("\n");
}

// Without a deadline of its own, a missed change would hang until the
// test's timeout and name nothing.
test("waitForOutput gives up at its deadline and names what it waited for and the end of fx's output", async () => {
  ptyOutput = `${"x".repeat(2100)}\x1b[?25lend`;
  try {
    const failure = await waitForOutput(() => false, "a change that never comes", 50, new Promise<never>(() => {})).then(
      () => null,
      (error: Error) => error,
    );
    const lines = failure?.message.split("\n") ?? [];
    expect(lines).toEqual([
      "waited 50 ms for a change that never comes; fx wrote 2109 bytes",
      `last 2000 bytes of output: ${JSON.stringify(`${"x".repeat(1991)}\x1b[?25lend`)}`,
    ]);
    expect(lines.join("")).not.toMatch(/[\x00-\x1f\x7f]/);
  } finally {
    ptyOutput = "";
  }
}, 5_000);

function writeToFx(bytes: string): void {
  ptyFx!.terminal!.write(bytes);
}

// tmux keeps the kitty clipboard protocol (OSC 5522) from the pane, and tmux
// 3.7 and later answer its mode query (DECRQM 5522) themselves with "not
// recognized". So these tests are the terminal themselves: they run fx on its
// own pty and answer the way Ghostty 1.4 and kitty answer over SSH.
// A test that sets `answer` gets every gateway request; the others get one
// final reply. With `stderrToFile`, fx's stderr goes to `stderrPath`, not to
// the pty. `env` adds the names a test needs.
async function startFxOnPty(
  answer?: (body: string) => Response | Promise<Response>,
  spawn: { stderrToFile?: boolean; env?: Record<string, string> } = {},
): Promise<void> {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-terminal-clipboard-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
  const options = {
    models: [{
      id: FAKE_GATEWAY_MODEL,
      type: "language",
      tags: ["vision", "file-input", "tool-use"],
      context_window: 200_000,
      max_tokens: 8_000,
    }],
  };
  gateway = answer
    ? startDynamicFakeGateway(answer, options)
    : startFakeGateway([fakeGatewayFinalText("clipboard image received")], options);

  ptyOutput = "";
  let args: string[] = [];
  let bin: string | undefined;
  if (spawn.stderrToFile) {
    stderrPath = join(root, "stderr.log");
    writeFileSync(stderrPath, "");
    args = ["-c", 'exec "$0" 2>"$1"', FX_BIN, stderrPath];
    bin = "/bin/sh";
  }
  ptyFx = bunSpawnFx(args, {
    bin,
    cwd: workspace,
    env: fxChildEnv({
      HOME: home,
      TERM: "xterm-256color",
      NO_COLOR: "1",
      // fx is on the far side of SSH, so the terminal must send the image.
      SSH_CONNECTION: "203.0.113.7 52144 198.51.100.9 22",
      TMUX: undefined,
      AI_GATEWAY_API_KEY: "fake-terminal-clipboard-key",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      ...spawn.env,
    }),
    terminal: {
      cols: 112,
      rows: 32,
      data(terminal, chunk) {
        const text = Buffer.from(chunk).toString("latin1");
        ptyOutput += text;
        // Answer the queries every terminal answers.
        if (text.includes("\x1b[6n")) terminal.write("\x1b[32;1R");
        if (text.includes("\x1b[c")) terminal.write("\x1b[?62;22;52c");
        const wake = onPtyOutput;
        onPtyOutput = null;
        wake?.();
      },
    },
  });
  await waitForOutput(() => visibleText(ptyOutput).includes("Run /help for commands"), "the composer");
}

// Presses Ctrl+V and waits for fx to ask the terminal for the image.
async function requestClipboardImage(): Promise<void> {
  const beforeRequest = ptyOutput.length;
  writeToFx("\x16");
  await waitForOutput(
    () => ptyOutput.slice(beforeRequest).includes(CLIPBOARD_IMAGE_REQUEST),
    "the clipboard request",
  );
}

test(
  "Ctrl+V over SSH attaches the image the terminal sends with OSC 5522",
  async () => {
    await startFxOnPty();
    await requestClipboardImage();
    writeToFx("\x1b[?5522;2$y");
    writeToFx("\x1b]5522;type=read:status=OK\x1b\\");
    writeToFx(`\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64}\x1b\\`);
    writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
    await waitForOutput(() => visibleText(ptyOutput).includes("[Image 1]"), "the image badge");

    writeToFx(" describe");
    writeToFx("\r");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #1] describe");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    // No byte of the reply reached the composer or the screen.
    expect(visibleText(ptyOutput)).not.toContain("status=");
    expect(visibleText(ptyOutput)).not.toContain(ONE_PIXEL_PNG_BASE64.slice(0, 16));
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "OSC 5522 chunked multi-packet image paste handles ESC abort and ignores protocol bytes",
  async () => {
    await startFxOnPty();
    // 1. Mid-packet ESC abort leaves no protocol bytes in the composer; trailing key stays routed.
    await requestClipboardImage();
    writeToFx("\x1b[?5522;2$y");
    writeToFx(
      "\x1b]5522;type=read:status=OK\x1b\\\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;AAAA\x1bX\x1b]5522;type=read:status=DONE\x1b\\",
    );
    await waitForOutput(() => visibleText(ptyOutput).includes("unreadable clipboard image"), "the malformed notice");
    expect(visibleText(ptyOutput)).not.toContain("status=DATA");

    // 2. Valid multi-packet PNG split across packet boundaries inside one write attaches cleanly.
    const before = ptyOutput.length;
    await requestClipboardImage();
    const mid = Math.floor(ONE_PIXEL_PNG_BASE64.length / 8) * 4;
    const stream =
      "\x1b[?5522;2$y" +
      "\x1b]5522;type=read:status=OK\x1b\\" +
      `\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64.slice(0, mid)}\x1b\\` +
      `\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64.slice(mid)}\x1b\\` +
      "\x1b]5522;type=read:status=DONE\x1b\\";
    writeToFx(stream);
    await waitForOutput(() => visibleText(ptyOutput.slice(before)).includes("[Image 1]"), "the multi-packet image badge");

    writeToFx(" ok\r");
    await waitForGatewayRequest();
    expect(finalUserText()).toBe("[Image #1] ok");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expect(visibleText(ptyOutput.slice(before))).not.toContain("status=");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "OSC 5522 stays alive and responsive across seeded random malformed chunk splits (outside fuzz)",
  async () => {
    await startFxOnPty();
    let state = 0x55221227 >>> 0;
    const nextU32 = () => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return state;
    };
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=!";
    for (let i = 0; i < 25; i += 1) {
      const len = 1 + (nextU32() % 512);
      let payload = "";
      for (let j = 0; j < len; j += 1) payload += alphabet[nextU32() % alphabet.length];
      const kind = nextU32() % 5;
      const seq =
        kind === 0
          ? `\x1b]5522;type=read:status=OK\x1b\\\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${payload}\x1bZ\x1b]5522;type=read:status=DONE\x1b\\`
          : kind === 1
            ? `\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${"A".repeat(9000)}\x1b\\`
            : kind === 2
              ? `\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;!!!!${payload}\x1b\\`
              : kind === 3
                ? "\x1b]5522;type=read:status=OK\x07\x1b]5522;type=read:status=DONE\x07"
                : `\x1b]5522;${payload}\x1b\x1b\\`;
      let off = 0;
      while (off < seq.length) {
        const step = 1 + (nextU32() % Math.min(128, seq.length - off));
        writeToFx(seq.slice(off, off + step));
        off += step;
      }
    }
    const before = ptyOutput.length;
    writeToFx("OSC_FUZZ_OK");
    await waitForOutput(() => visibleText(ptyOutput.slice(before)).includes("OSC_FUZZ_OK"), "post-fuzz echo");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

// Two overlaps:
// a paste event's listing, or the terminal's image reply, in the same read
// as the start of a bracketed paste (`input_paste_runtime.pasteArriving`).
test(
  "a paste event that comes while a bracketed paste is still arriving asks the terminal for nothing, and the paste arrives whole",
  async () => {
    await startFxOnPty();
    const before = ptyOutput.length;
    const readRequest = "\x1b]5522;type=read:pw=c2VjcmV0MTIz";
    writeToFx(
      "\x1b]5522;type=read:status=OK:pw=c2VjcmV0MTIz\x1b\\" +
        `\x1b]5522;type=read:status=DATA:mime=Lg==;${Buffer.from("text/plain").toString("base64")}\x1b\\` +
        "\x1b]5522;type=read:status=DONE\x1b\\" +
        "\x1b[200~userA",
    );
    await waitForOutput(
      () => visibleText(ptyOutput.slice(before)).includes(PASTE_ARRIVING_NOTICE) || ptyOutput.slice(before).includes(readRequest),
      "the notice or a read request",
    );
    const asked = ptyOutput.slice(before).includes(readRequest);
    // A terminal answers a read request at once, so its reply would land
    // inside the paste that is still arriving.
    if (asked) {
      writeToFx(
        "\x1b]5522;type=read:status=OK\x1b\\" +
          `\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from("cliptext").toString("base64")}\x1b\\` +
          "\x1b]5522;type=read:status=DONE\x1b\\",
      );
    }
    writeToFx("userB\x1b[201~");
    await waitForOutput(() => visibleText(ptyOutput.slice(before)).includes("userB"), "the end of the paste");

    const screen = visibleText(ptyOutput.slice(before));
    expect(asked).toBe(false);
    expect(screen).toContain(PASTE_ARRIVING_NOTICE);
    expect(screen).toContain("userAuserB");
    expect(screen).not.toContain("5522");
    expect(screen).not.toContain("cliptext");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

// Pasting a paste event's text keeps the escape decoder, so the start of a
// bracketed paste's marker read with the text is not lost, and the rest of
// the paste never arrives as keys.
test(
  "a paste event's text that comes with the start of a bracketed paste's start marker keeps the marker, so the paste is neither typed nor sent",
  async () => {
    await startFxOnPty();
    const before = ptyOutput.length;
    writeToFx(
      "\x1b]5522;type=read:status=OK:pw=c2VjcmV0MTIz\x1b\\" +
        `\x1b]5522;type=read:status=DATA:mime=Lg==;${Buffer.from("text/plain").toString("base64")}\x1b\\` +
        "\x1b]5522;type=read:status=DONE\x1b\\",
    );
    await waitForOutput(() => ptyOutput.slice(before).includes("\x1b]5522;type=read:pw=c2VjcmV0MTIz"), "the read request");
    // The text and the first bytes of the start marker come in one read.
    writeToFx(
      "\x1b]5522;type=read:status=OK\x1b\\" +
        `\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from("cliptext").toString("base64")}\x1b\\` +
        "\x1b]5522;type=read:status=DONE\x1b\\" +
        "\x1b[20",
    );
    await waitForOutput(
      () => visibleText(ptyOutput.slice(before)).includes("cliptext"),
      "the paste event's text in the composer",
    );
    // Read as keys, this carriage return would send "cliptext0~body".
    writeToFx("0~body\r\x1b[201~");
    await waitForOutput(
      () => (gateway?.requestCount() ?? 0) > 0 || visibleText(ptyOutput.slice(before)).includes("cliptextbody"),
      "the whole paste in the composer, or a request",
    );
    expect(gateway!.requestCount()).toBe(0);

    writeToFx("\r");
    await waitForGatewayRequest();
    // The carriage return inside the paste is a newline in it.
    expect(finalUserText()).toBe("cliptextbody\n");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "Ctrl+V over SSH: an image the terminal sends while a bracketed paste is still arriving stays out of the composer, and the paste arrives whole",
  async () => {
    await startFxOnPty();
    await requestClipboardImage();
    writeToFx("\x1b[?5522;2$y");
    const before = ptyOutput.length;
    writeToFx(
      "\x1b]5522;type=read:status=OK\x1b\\" +
        `\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64}\x1b\\` +
        "\x1b]5522;type=read:status=DONE\x1b\\" +
        "\x1b[200~imgA",
    );
    await waitForOutput(
      () => {
        const screen = visibleText(ptyOutput.slice(before));
        return screen.includes(PASTE_ARRIVING_NOTICE) || screen.includes("[Image");
      },
      "the notice or the image badge",
    );
    writeToFx("imgB\x1b[201~");
    await waitForOutput(() => visibleText(ptyOutput.slice(before)).includes("imgB"), "the end of the paste");

    const screen = visibleText(ptyOutput.slice(before));
    expect(screen).not.toContain("[Image");
    expect(screen).toContain(PASTE_ARRIVING_NOTICE);
    expect(screen).toContain("imgAimgB");
    expect(screen).not.toContain("status=");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "Ctrl+V puts one space between the clipboard image and the text typed after it",
  async () => {
    await startFxOnPty();
    await requestClipboardImage();
    writeToFx("\x1b[?5522;2$y");
    writeToFx("\x1b]5522;type=read:status=OK\x1b\\");
    writeToFx(`\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64}\x1b\\`);
    writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
    await waitForOutput(() => visibleText(ptyOutput).includes("[Image 1]"), "the image badge");

    writeToFx("a");
    writeToFx("\r");
    await waitForGatewayRequest();

    expect(finalUserText()).toBe("[Image #1] a");
    expect(userParts().filter((part) => part.type === "file")).toHaveLength(1);
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "a clipboard reply that stalls inside its prefix never reaches the composer",
  async () => {
    await startFxOnPty();
    await requestClipboardImage();
    writeToFx("\x1b[?5522;2$y");

    // The network stalls after the first bytes of the next packet. With a
    // request open, fx holds them, gives up after a second, and says so.
    const beforeStall = ptyOutput.length;
    writeToFx("\x1b]5");
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeStall)).includes("didn't send the clipboard image"),
      "the timeout notice",
    );

    // The rest of the packet arrives late, then the person types.
    writeToFx("522;type=read:status=OK\x1b\\");
    writeToFx("zq9");
    await waitForOutput(() => visibleText(ptyOutput.slice(beforeStall)).includes("zq9"), "the typed text");

    const screen = visibleText(ptyOutput.slice(beforeStall));
    expect(screen).not.toContain("type=read");
    expect(screen).not.toContain("5522");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

const KEY_FIELD_IMAGE_NOTICE = "Image not attached while a sign-in field is open; paste again";

function hexBytes(text: string): string[] {
  return [...Buffer.from(text, "latin1")].map((byte) => byte.toString(16).padStart(2, "0"));
}

// The text fx wrote to its pty from `from` on, decoded as UTF-8, without
// escape sequences.
function ptyText(from = 0): string {
  return visibleText(Buffer.from(ptyOutput.slice(from), "latin1").toString("utf8"));
}

// The screen fx's pty output draws now, rebuilt on fx's own terminal engine
// through `fx replay`, one row per string with trailing blanks removed.
function ptyScreen(): string[] {
  // A tape header (src/core/workspace/record_tape.zig buildHeader) and one
  // stdout frame holding every byte.
  const bytes = Buffer.from(ptyOutput, "latin1");
  const header = Buffer.alloc(18);
  header.write("FXTP\x01", 0, "binary");
  header.writeUInt16LE(112, 5);
  header.writeUInt16LE(32, 7);
  header.writeBigInt64LE(0n, 9);
  header.writeUInt8(0, 17);
  const frame = Buffer.alloc(9);
  frame.writeInt32LE(0, 0);
  frame.writeUInt8(1, 4);
  frame.writeUInt32LE(bytes.length, 5);
  const tapePath = join(root!, "pty.fxtape");
  const gridPath = join(root!, "pty.grid.txt");
  writeFileSync(tapePath, Buffer.concat([header, frame, bytes]));
  const replay = bunSpawnFxSync(["replay", tapePath, "--golden", gridPath], {
    env: fxChildEnv({ HOME: join(root!, "home"), FX_AUTO_UPGRADE: "0", FX_SOUND: "0" }),
    stdout: "pipe",
    stderr: "pipe",
  });
  if (replay.exitCode !== 0) throw new Error(`fx replay failed: ${replay.stderr.toString()}`);
  return readFileSync(gridPath, "utf8").split("\n")
    .filter((line) => line.startsWith("|") && line.endsWith("|"))
    .map((line) => line.slice(1, -1).trimEnd());
}

test(
  "Ctrl+V over SSH: an image the terminal sends after a /provider key field opened stays out of the key line, and the key stays masked",
  async () => {
    await startFxOnPty(undefined, { stderrToFile: true });
    await requestClipboardImage();
    writeToFx("\x1b[?5522;2$y");

    writeToFx("/provider vercel api-key ");
    await waitForOutput(() => ptyText().includes("new · paste a key"), "the key menu");
    writeToFx("\x1b[B");
    writeToFx("\r");
    await waitForOutput(
      () => ptyText().includes("Paste or type a key") && ptyText().includes("enter saves"),
      "the key field",
    );
    const beforeKey = ptyOutput.length;
    writeToFx("zq7kx");
    await waitForOutput(() => ptyText(beforeKey).includes("\u2022".repeat(5)), "the masked key");

    const beforeReply = ptyOutput.length;
    writeToFx("\x1b]5522;type=read:status=OK\x1b\\");
    writeToFx(`\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64}\x1b\\`);
    writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
    await waitForOutput(
      () => ptyText(beforeReply).includes(KEY_FIELD_IMAGE_NOTICE) || ptyText(beforeReply).includes("[Image"),
      "the reply's outcome",
    );
    expect(ptyText(beforeReply)).toContain(KEY_FIELD_IMAGE_NOTICE);
    expect(ptyScreen().join("\n")).toContain(KEY_FIELD_IMAGE_NOTICE);

    // Keys typed after the reply still go to the masked field.
    const beforeTyped = ptyOutput.length;
    writeToFx("wv");
    await waitForOutput(() => ptyText(beforeTyped).includes("\u2022".repeat(7)), "the longer masked key");
    const typed = ptyScreen();
    expect(typed).toContain("┃ /provider vercel api-key");
    expect(typed.join("\n")).toContain("enter saves");
    expect(typed.join("\n")).not.toContain("[Image");
    expect(typed.join("\n")).not.toContain("zq7kx");

    // Escape, as a terminal sends it with the kitty keyboard protocol on.
    writeToFx("\x1b[27u");
    await waitForOutput(() => !ptyScreen().join("\n").includes("enter saves"), "the key field to close");
    const closed = ptyScreen().join("\n");
    expect(closed).not.toContain("[Image");
    expect(closed).not.toContain("zq7kxwv");
    // No frame fx drew showed the key or an image badge.
    expect(ptyText()).not.toContain("zq7kx");
    expect(ptyText()).not.toContain("[Image");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

// The staged key field of the sign-in picker, which is not the inline
// `/provider` one, holds the composer the same way
// (`provider_picker_runtime.keyEntryHoldsComposer`).
tmuxTest(
  "a paste event's image the terminal sends after the sign-in picker's staged key field opened stays out of the composer, and the key stays masked",
  async () => {
    // No credential and no skip, so fx opens its sign-in picker.
    const active = await startFx(false, 1, false, undefined, undefined, {
      SSH_CONNECTION: "203.0.113.7 52144 198.51.100.9 22",
      FX_TEST_SKIP_ONBOARDING: "0",
    });
    await active.waitForPane((pane) => pane.includes("Add an API key"), TIMEOUT);
    // A paste event while the picker lists sign-in options targets the
    // composer and closes the picker; fx asks the terminal for the image.
    await active.sendHexBytes(hexBytes("\x1b]5522;type=read:status=OK:pw=c2VjcmV0MTIz\x1b\\"));
    await active.sendHexBytes(hexBytes(`\x1b]5522;type=read:status=DATA:mime=Lg==;${Buffer.from("image/png").toString("base64")}\x1b\\`));
    await active.sendHexBytes(hexBytes("\x1b]5522;type=read:status=DONE\x1b\\"));
    await active.waitForPane((pane) => !pane.includes("Add an API key"), TIMEOUT);

    // A prompt with no credential opens the sign-in picker again.
    await active.sendLiteralText("hello");
    await active.sendKeys("Enter");
    await active.waitForPane((pane) => pane.includes("Add an API key"), TIMEOUT);
    for (let step = 0; step < 10; step++) {
      if ((await active.capturePane()).includes("› Add an API key")) break;
      await active.sendKeys("Down");
      await active.waitForPane((pane) => pane.includes("›"), TIMEOUT);
    }
    await active.waitForPane((pane) => pane.includes("› Add an API key"), TIMEOUT);
    await active.sendKeys("Enter");
    await active.waitForPane((pane) => pane.includes("Paste your AI Gateway API key") && pane.includes("enter saves"), TIMEOUT);
    await active.sendLiteralText("zq7kx");
    await active.waitForPane((pane) => pane.includes("\u2022".repeat(5)), TIMEOUT);

    await active.sendHexBytes(hexBytes("\x1b]5522;type=read:status=OK\x1b\\"));
    await active.sendHexBytes(hexBytes(`\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64}\x1b\\`));
    await active.sendHexBytes(hexBytes("\x1b]5522;type=read:status=DONE\x1b\\"));
    const answered = await active.waitForPane(
      (pane) => pane.includes(KEY_FIELD_IMAGE_NOTICE) || pane.includes("[Image"),
      TIMEOUT,
    );
    expect(answered).not.toContain("[Image");
    expect(answered).toContain(KEY_FIELD_IMAGE_NOTICE);

    await active.sendLiteralText("wv");
    const typed = await active.waitForPane((pane) => pane.includes("\u2022".repeat(7)), TIMEOUT);
    expect(typed).toContain("Paste your AI Gateway API key");
    expect(typed).not.toContain("[Image");
    expect(typed).not.toContain("zq7kx");

    await active.sendKeys("Escape");
    const closed = await active.waitForPane((pane) => !pane.includes("enter saves"), TIMEOUT);
    expect(closed).not.toContain("[Image");
    expect(closed).not.toContain("zq7kxwv");
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
  },
  TIMEOUT,
);

function sendPasteEventListing(passwordBase64: string, mimes: string): void {
  writeToFx(`\x1b]5522;type=read:status=OK:pw=${passwordBase64}\x1b\\`);
  writeToFx(`\x1b]5522;type=read:status=DATA:mime=Lg==;${Buffer.from(mimes).toString("base64")}\x1b\\`);
  writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
}

const KEY_FIELD_PASTE_NOTICE = "Paste not added while a sign-in field is open; paste again";
// fx's output is read as latin1, so a mask bullet is its three UTF-8 bytes.
const MASK_BULLET = Buffer.from("\u2022", "utf8").toString("latin1");

// The longest run of mask bullets in `output`.
function longestMask(output: string): number {
  let longest = 0;
  for (const run of output.match(new RegExp(`(?:${MASK_BULLET})+`, "g")) ?? []) {
    longest = Math.max(longest, run.length / MASK_BULLET.length);
  }
  return longest;
}

// A paste event's text that fx asked for the composer arrives after a key
// field opened, in the same read as the start of a bracketed paste of the
// key, whose end comes in a later read (`input_paste_runtime.pasteDecodedText`).
for (const tail of ["part2\x1b[201~", "part2\r\x1b[201~"]) {
  test(
    `a paste event's text for the composer that lands while a key paste is still arriving drops alone, and the key arrives whole${tail.includes("\r") ? " with its Enter ignored" : ""}`,
    async () => {
      await startFxOnPty();
      const beforeListing = ptyOutput.length;
      sendPasteEventListing("c2VjcmV0MTIz", "text/plain");
      await waitForOutput(
        () => ptyOutput.slice(beforeListing).includes("\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\"),
        "the paste event text read request",
      );

      const beforeField = ptyOutput.length;
      writeToFx("/provider vercel api-key ");
      await waitForOutput(() => visibleText(ptyOutput.slice(beforeField)).includes("paste a key"), "the key choices");
      const beforeEntry = ptyOutput.length;
      writeToFx("\x1b[B");
      writeToFx("\r");
      await waitForOutput(() => visibleText(ptyOutput.slice(beforeEntry)).includes("enter saves"), "the key field");

      const beforeBurst = ptyOutput.length;
      writeToFx(
        "\x1b]5522;type=read:status=OK\x1b\\" +
          `\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from("clip text").toString("base64")}\x1b\\` +
          "\x1b]5522;type=read:status=DONE\x1b\\" +
          "\x1b[200~sk-part1",
      );
      await waitForOutput(
        () => visibleText(ptyOutput.slice(beforeBurst)).includes(KEY_FIELD_PASTE_NOTICE),
        "the dropped composer text's notice",
      );
      const beforeTail = ptyOutput.length;
      writeToFx(tail);
      // fx before this fix typed the end of the key as keys, and an Enter in
      // it saved the half key.
      await waitForOutput(
        () => longestMask(ptyOutput.slice(beforeTail)) >= 5 || visibleText(ptyOutput.slice(beforeTail)).includes("Saving the key"),
        "the key's mask",
      );

      const after = ptyOutput.slice(beforeTail);
      expect(visibleText(after)).not.toContain("Saving the key");
      expect(longestMask(after)).toBe("sk-part1part2".length);
      expect(visibleText(ptyOutput.slice(beforeBurst))).not.toContain("clip text");
      expect(ptyFx!.exitCode).toBeNull();
    },
    TIMEOUT,
  );
}

// The key a test saves with `/provider vercel api-key `, and the key the
// person copied, which no paste that starts while the first one saves may
// put in the composer (`RULES.md` S3).
const SAVE_KEY = "fxsentinel-save-key";
const COPIED_KEY = "sk-LEAKED-WHILE-SAVING-6089";
const SAVED_KEY_NOTICE = "Saved the API key";

// A Gateway key check that holds its answer until `release`, so a test acts
// while fx says "saving the key...". fx sends the check to
// `FX_TEST_GATEWAY_CREDITS_URL` (`src/gateway/client.zig`); a request with
// any other key, such as the launch's credits check, is refused at once.
function startHeldKeyCheck(key: string) {
  let release!: () => void;
  const released = new Promise<void>((resolve) => {
    release = resolve;
  });
  let noteRequest!: () => void;
  const requestArrived = new Promise<void>((resolve) => {
    noteRequest = resolve;
  });
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    // The held answer outlasts Bun's 10 second default; the test's own
    // timeout bounds it.
    idleTimeout: 0,
    async fetch(request) {
      if (request.headers.get("authorization") !== `Bearer ${key}`) return new Response("unavailable", { status: 503 });
      noteRequest();
      await released;
      return Response.json({ data: [] });
    },
  });
  const url = `http://127.0.0.1:${server.port}/coding-agent/v1/models`;
  // Resolves once fx sends the key check, or fails after `timeoutMs`.
  // afterEach closes a wait that a test left open (`closeWaits`).
  const requested = (timeoutMs = WAIT_TIMEOUT_MS): Promise<void> =>
    new Promise((resolve, reject) => {
      const close = () => {
        openWaits.delete(close);
        clearTimeout(deadline);
      };
      openWaits.add(close);
      const deadline = setTimeout(() => {
        close();
        reject(new Error(`waited ${timeoutMs} ms for fx's request to the held key check at ${url}`));
      }, timeoutMs);
      void requestArrived.then(() => {
        close();
        resolve();
      });
    });
  return {
    url,
    requested,
    release,
    stop: () => server.stop(true),
  };
}

// fx's trace goes to its own folder, made before fx starts, so a test can
// wait on it from fx's first line.
function heldKeySaveEnv(): Record<string, string> {
  return {
    FX_TEST_GATEWAY_CREDITS_URL: keyCheck!.url,
    FX_DISABLE_KEYCHAIN: "1",
    ...inputTraceEnv(),
  };
}

function inputTraceEnv(): Record<string, string> {
  keySaveTraceDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-key-save-trace-")));
  writeFileSync(keySaveTracePath(), "");
  return {
    FX_TRACE_LOG: keySaveTracePath(),
    FX_TRACE_SCOPES: "input,clipboard",
  };
}

function keySaveTracePath(): string {
  return join(keySaveTraceDir!, "trace.log");
}

function keySaveTrace(from = 0): string {
  return readFileSync(keySaveTracePath(), "latin1").slice(from);
}

// Resolves once fx's trace holds `text` after byte `from`.
function keySaveTraceHolds(text: string, from: number, timeoutMs = WAIT_TIMEOUT_MS): Promise<void> {
  const trace = keySaveTracePath();
  const label = `${JSON.stringify(text)} in fx's trace after byte ${from}`;
  return watchUntil(trace, () => keySaveTrace(from).includes(text), label, trace, timeoutMs);
}

// Without a deadline of its own, a trace line that never comes would hang
// until the test's timeout and name nothing.
test("keySaveTraceHolds gives up at its deadline and names the text and the end of fx's trace", async () => {
  keySaveTraceDir = realpathSync(mkdtempSync(join(tmpdir(), "fx-key-save-trace-")));
  const before = "paste begin owner=composer\n";
  const after = `${"y".repeat(2100)}\n\x1b[0mend`;
  writeFileSync(keySaveTracePath(), before + after);
  const failure = await keySaveTraceHolds("paste begin owner=composer", before.length, 50).then(
    () => null,
    (error: Error) => error,
  );
  const lines = failure?.message.split("\n") ?? [];
  expect(lines).toEqual([
    `waited 50 ms for "paste begin owner=composer" in fx's trace after byte ${before.length}; ${keySaveTracePath()} holds:`,
    `...${JSON.stringify(after.slice(-2000))}`,
  ]);
  expect(lines.join("")).not.toMatch(/[\x00-\x1f\x7f]/);
}, 5_000);

// Without a deadline, a key check fx never sends would hang until the
// test's timeout and name nothing.
test("a held key check's request wait gives up at its deadline and names the key check", async () => {
  keyCheck = startHeldKeyCheck(SAVE_KEY);
  const failure = await keyCheck.requested(50).then(
    () => null,
    (error: Error) => error,
  );
  expect(failure?.message).toBe(`waited 50 ms for fx's request to the held key check at ${keyCheck.url}`);
}, 5_000);

// What fx's trace must never hold, and what the test must find in it.
function expectKeySaveTrace(from: number, line: string): void {
  expect(keySaveTrace(from)).toContain(line);
  expect(keySaveTrace()).not.toContain(COPIED_KEY);
}

// Types `/provider vercel api-key `, picks a new key, types `SAVE_KEY`, and
// presses Enter, then waits until fx says it saves the key and its check
// waits for `keyCheck.release()`.
async function startPtyKeySave(): Promise<void> {
  const beforeField = ptyOutput.length;
  writeToFx("/provider vercel api-key ");
  await waitForOutput(() => visibleText(ptyOutput.slice(beforeField)).includes("paste a key"), "the key choices");
  const beforeEntry = ptyOutput.length;
  writeToFx("\x1b[B");
  writeToFx("\r");
  await waitForOutput(() => visibleText(ptyOutput.slice(beforeEntry)).includes("enter saves"), "the key field");
  const beforeKey = ptyOutput.length;
  writeToFx(SAVE_KEY);
  await waitForOutput(() => longestMask(ptyOutput.slice(beforeKey)) >= 5, "the masked key");
  const beforeSave = ptyOutput.length;
  writeToFx("\r");
  await waitForOutput(() => visibleText(ptyOutput.slice(beforeSave)).includes("Saving the key"), "the key save");
  await keyCheck!.requested();
}

// Lets the held key check answer and waits for fx to say the key saved.
async function endPtyKeySave(): Promise<void> {
  const beforeSaved = ptyOutput.length;
  keyCheck!.release();
  await waitForOutput(() => visibleText(ptyOutput.slice(beforeSaved)).includes(SAVED_KEY_NOTICE), "the end of the key save");
}

// Types a marker and returns the screen once it shows: fx read all input
// before the marker by then.
async function screenAfterMarker(): Promise<string> {
  const beforeMarker = ptyOutput.length;
  writeToFx("after-marker");
  await waitForOutput(() => visibleText(ptyOutput.slice(beforeMarker)).includes("after-marker"), "the typed marker");
  return ptyScreen().join("\n");
}

test(
  "a paste event while a /provider key saves reads no clipboard, and text the terminal sends once the save ended stays out of the composer",
  async () => {
    keyCheck = startHeldKeyCheck(SAVE_KEY);
    await startFxOnPty(undefined, { stderrToFile: true, env: heldKeySaveEnv() });
    await startPtyKeySave();

    const beforeListing = ptyOutput.length;
    sendPasteEventListing("c2VjcmV0MTIz", "text/plain");
    const readRequest = "\x1b]5522;type=read:pw=c2VjcmV0MTIz";
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeListing)).includes(KEY_FIELD_PASTE_NOTICE) ||
        ptyOutput.slice(beforeListing).includes(readRequest),
      "the paste event's outcome",
    );
    // fx before this fix asked the terminal for the clipboard here.
    expect(ptyOutput.slice(beforeListing)).not.toContain(readRequest);
    expect(visibleText(ptyOutput.slice(beforeListing))).toContain(KEY_FIELD_PASTE_NOTICE);
    // The save still runs here: only the test lets its key check answer.
    expectKeySaveTrace(0, "paste event read refused reason=entry_holds_composer");

    await endPtyKeySave();
    // The reply a terminal that got the read request sends, after the save.
    writeToFx(
      "\x1b]5522;type=read:status=OK\x1b\\" +
        `\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from(COPIED_KEY).toString("base64")}\x1b\\` +
        "\x1b]5522;type=read:status=DONE\x1b\\",
    );
    const screen = await screenAfterMarker();
    expect(screen).toContain("after-marker");
    expect(screen).not.toContain(COPIED_KEY);
    expect(visibleText(ptyOutput)).not.toContain(COPIED_KEY);
    expect(keySaveTrace()).not.toContain(COPIED_KEY);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "a bracketed paste that starts while a /provider key saves stays out of the composer when it ends after the save",
  async () => {
    keyCheck = startHeldKeyCheck(SAVE_KEY);
    await startFxOnPty(undefined, { stderrToFile: true, env: heldKeySaveEnv() });
    await startPtyKeySave();

    const traceFrom = keySaveTrace().length;
    // Register the trace watch before sending the paste start so a fast trace
    // write cannot race with watcher setup.
    const pasteBegun = keySaveTraceHolds("paste begin owner=composer", traceFrom);
    writeToFx(`\x1b[200~${COPIED_KEY}`);
    // More of the paste keeps arriving while the save ends, so the paste
    // does not end as stalled (`paste_framing.paste_stall_ms`).
    const keepArriving = setInterval(() => writeToFx("x"), 200);
    try {
      // The save may end only once fx read the paste's start: a paste that
      // starts after the save went to the composer, as the person's own.
      await pasteBegun;
      await endPtyKeySave();
    } finally {
      clearInterval(keepArriving);
    }
    const beforeEnd = ptyOutput.length;
    writeToFx("\x1b[201~");
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeEnd)).includes(KEY_FIELD_PASTE_NOTICE) ||
        visibleText(ptyOutput.slice(beforeEnd)).includes(COPIED_KEY) ||
        visibleText(ptyOutput.slice(beforeEnd)).includes(STALLED_PASTE_NOTICE),
      "the paste's end",
    );
    expect(visibleText(ptyOutput.slice(beforeEnd))).toContain(KEY_FIELD_PASTE_NOTICE);
    // The paste kept no byte, and was dropped as one the key entry held.
    expectKeySaveTrace(traceFrom, "paste end owner=composer bytes=0");
    expectKeySaveTrace(traceFrom, "composer paste dropped bytes=");
    expectKeySaveTrace(traceFrom, "reason=entry_holds_composer");
    const screen = await screenAfterMarker();
    expect(screen).not.toContain(COPIED_KEY);
    expect(visibleText(ptyOutput)).not.toContain(COPIED_KEY);
    expect(readFileSync(stderrPath!, "utf8")).toBe("");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

tmuxTest(
  "Ctrl+V while a /provider key saves reads no clipboard text, then or after the save ends",
  async () => {
    keyCheck = startHeldKeyCheck(SAVE_KEY);
    const active = await startFx(true, 1, false, undefined, undefined, heldKeySaveEnv());
    setFakeClipboardText(COPIED_KEY);
    await active.sendLiteralText("/provider vercel api-key ");
    await active.waitForPane((pane) => pane.includes("paste a key"), TIMEOUT);
    await active.sendKeys("Down");
    await active.sendKeys("Enter");
    await active.waitForPane((pane) => pane.includes("enter saves"), TIMEOUT);
    await active.sendLiteralText(SAVE_KEY);
    await active.waitForPane((pane) => pane.includes("\u2022".repeat(5)), TIMEOUT);
    await active.sendKeys("Enter");
    await keyCheck.requested();
    await active.waitForPane((pane) => pane.includes("Saving the key"), TIMEOUT);

    await active.sendKeys("C-v");
    const refused = await active.waitForPane(
      (pane) => pane.includes("Paste not added") || pane.includes(COPIED_KEY),
      TIMEOUT,
    );
    // fx runs no clipboard text read for this Ctrl+V.
    expect(fakeClipboardTextReads()).toBe(0);
    expect(refused).toContain(KEY_FIELD_PASTE_NOTICE);
    // The save still runs here: only the test lets its key check answer.
    expectKeySaveTrace(0, "ctrl+v clipboard read refused reason=entry_holds_composer");

    keyCheck.release();
    const saved = await active.waitForText(SAVED_KEY_NOTICE, TIMEOUT);
    expect(saved).not.toContain(COPIED_KEY);
    expect(await active.captureFullScrollback()).not.toContain(COPIED_KEY);
    expect(fakeClipboardTextReads()).toBe(0);
    expect(keySaveTrace()).not.toContain(COPIED_KEY);
    expectCleanRuntime(active);
  },
  TIMEOUT,
);

test(
  "kitty paste event enables mode 5522 on startup and disables it on exit",
  async () => {
    await startFxOnPty();
    expect(ptyOutput).toContain("\x1b[?5522h");

    const beforeExit = ptyOutput.length;
    writeToFx("\x03");
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeExit)).includes("press ctrl+c again to exit"),
      "the ctrl+c exit prompt",
    );
    writeToFx("\x03");
    await ptyFx!.exited;

    expect(ptyFx!.exitCode).toBe(0);
    expect(ptyOutput.slice(beforeExit)).toContain("\x1b[?5522l");
  },
  TIMEOUT,
);

test(
  "kitty paste event reads text/plain with password and pastes into composer",
  async () => {
    await startFxOnPty();
    const beforeListing = ptyOutput.length;
    sendPasteEventListing("c2VjcmV0MTIz", "text/plain");

    const expectedRead = "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\";
    await waitForOutput(
      () => ptyOutput.slice(beforeListing).includes(expectedRead),
      "the paste event text read request",
    );

    const beforeReply = ptyOutput.length;
    writeToFx("\x1b]5522;type=read:status=OK\x1b\\");
    writeToFx(
      `\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from("hello from a paste event").toString("base64")}\x1b\\`,
    );
    writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeReply)).includes("hello from a paste event"),
      "the pasted text in the composer",
    );

    const screen = visibleText(ptyOutput.slice(beforeListing));
    expect(screen).not.toContain("status=");
    expect(screen).not.toContain("secret123");
    expect(screen).not.toContain("c2VjcmV0MTIz");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "kitty paste event reads image/png when only image/png is listed",
  async () => {
    await startFxOnPty();
    const beforeListing = ptyOutput.length;
    sendPasteEventListing("c2VjcmV0MTIz", "image/png");

    const expectedRead = "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;aW1hZ2UvcG5n\x1b\\";
    await waitForOutput(
      () => ptyOutput.slice(beforeListing).includes(expectedRead),
      "the paste event image read request",
    );

    const beforeReply = ptyOutput.length;
    writeToFx("\x1b]5522;type=read:status=OK\x1b\\");
    writeToFx(`\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;${ONE_PIXEL_PNG_BASE64}\x1b\\`);
    writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeReply)).includes("[Image 1]"),
      "the pasted image badge",
    );

    const screen = visibleText(ptyOutput.slice(beforeListing));
    expect(screen).not.toContain("status=");
    expect(screen).not.toContain(ONE_PIXEL_PNG_BASE64.slice(0, 16));
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "kitty paste event EPERM disables mode 5522, shows notice, and leaves bracketed paste working",
  async () => {
    await startFxOnPty();
    const beforeListing = ptyOutput.length;
    sendPasteEventListing("c2VjcmV0MTIz", "text/plain");

    const expectedRead = "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\";
    await waitForOutput(
      () => ptyOutput.slice(beforeListing).includes(expectedRead),
      "the paste event text read request",
    );

    const beforeDenial = ptyOutput.length;
    writeToFx("\x1b]5522;type=read:status=EPERM\x1b\\");
    await waitForOutput(
      () =>
        ptyOutput.slice(beforeDenial).includes("\x1b[?5522l") &&
        visibleText(ptyOutput.slice(beforeDenial)).includes(
          "The terminal blocked fx from reading the clipboard, so fx turned off paste events. Paste again.",
        ),
      "paste events disable and denial notice",
    );

    const beforeBracketed = ptyOutput.length;
    writeToFx("\x1b[200~after\x1b[201~");
    await waitForOutput(
      () => visibleText(ptyOutput.slice(beforeBracketed)).includes("after"),
      "bracketed paste after denial",
    );
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

const PASTE_DROPPED_NOTICE = "This prompt doesn't take pasted text";

function sendPasteEventText(text: string): void {
  writeToFx("\x1b]5522;type=read:status=OK\x1b\\");
  writeToFx(`\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;${Buffer.from(text).toString("base64")}\x1b\\`);
  writeToFx("\x1b]5522;type=read:status=DONE\x1b\\");
}

// The main agent starts a subagent, and the subagent asks one question. fx
// sends a subagent's question to its parent, so main asks the person in its
// own box. The subagent asks only once the test calls `showQuestion`, so the
// test can open a menu first. `answers` gets each request that carries the
// person's answer.
function heldSubagentQuestion(question: string) {
  let showQuestion!: () => void;
  const shown = new Promise<void>((resolve) => {
    showQuestion = resolve;
  });
  const answers: string[] = [];
  const subagentQuestion = "PASTE_EVENT_SUBAGENT_QUESTION which way should I go?";
  const options = [{ label: "OptAlpha" }, { label: "OptBeta" }];
  const answer = async (body: string): Promise<Response> => {
    if (body.includes("PASTE_EVENT_SUBAGENT_TASK") && !body.includes("PASTE_EVENT_MAIN_TURN")) {
      if (body.includes('"ask_1"')) return fakeGatewayFinalText("SUBAGENT_DONE");
      await shown;
      return fakeGatewayToolCall("ask_1", "ask_user_question", {
        questions: [{ question: subagentQuestion, options }],
      });
    }
    if (!body.includes('"spawn_1"')) {
      return fakeGatewayToolCall("spawn_1", "subagent", {
        request: { action: "message", agent: "helper", message: "PASTE_EVENT_SUBAGENT_TASK" },
      });
    }
    if (body.includes('"main_ask_1"')) {
      answers.push(body);
      return fakeGatewayFinalText("MAIN_ANSWERED");
    }
    if (body.includes(subagentQuestion)) {
      return fakeGatewayToolCall("main_ask_1", "ask_user_question", { questions: [{ question, options }] });
    }
    return fakeGatewayFinalText("MAIN_DONE");
  };
  return { answer, answers, showQuestion };
}

async function runMainTurnWithHeldQuestion(): Promise<void> {
  writeToFx("PASTE_EVENT_MAIN_TURN\r");
  await waitForOutput(() => visibleText(ptyOutput).includes("MAIN_DONE"), "the main turn's reply");
}

async function waitForScreenText(text: string, since: number, label: string): Promise<void> {
  await waitForOutput(() => visibleText(ptyOutput.slice(since)).includes(text), label);
}

// Shows the held question, moves to its freeform row, and pastes `text` with
// a paste event, then sends the answer. Fails at once if fx drops the paste.
// Returns where fx's output stood when the answer was sent.
async function pasteEventIntoFreeformAnswer(
  held: ReturnType<typeof heldSubagentQuestion>,
  question: string,
  text: string,
): Promise<number> {
  const beforeQuestion = ptyOutput.length;
  held.showQuestion();
  await waitForScreenText(question, beforeQuestion, "main's question");

  const beforeUp = ptyOutput.length;
  writeToFx("\x1b[A");
  await waitForOutput(() => ptyOutput.length > beforeUp, "the freeform row");

  const beforePaste = ptyOutput.length;
  sendPasteEventListing("c2VjcmV0MTIz", "text/plain");
  const expectedRead = "\x1b]5522;type=read:pw=c2VjcmV0MTIz:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\";
  await waitForOutput(
    () =>
      ptyOutput.slice(beforePaste).includes(expectedRead) ||
      visibleText(ptyOutput.slice(beforePaste)).includes(PASTE_DROPPED_NOTICE),
    "the paste event read request or the drop notice",
  );
  expect(visibleText(ptyOutput.slice(beforePaste))).not.toContain(PASTE_DROPPED_NOTICE);

  const beforeReply = ptyOutput.length;
  sendPasteEventText(text);
  await waitForScreenText(text, beforeReply, "the pasted answer");

  const beforeSubmit = ptyOutput.length;
  writeToFx("\r");
  await waitForOutput(() => held.answers.length > 0, "main's next request");
  expect(held.answers[0]).toContain(text);
  return beforeSubmit;
}

test(
  "kitty paste event answers a freeform question over the /login key field and leaves the field open",
  async () => {
    const question = "QUESTION_OVER_KEY pick one";
    const held = heldSubagentQuestion(question);
    await startFxOnPty(held.answer);
    await runMainTurnWithHeldQuestion();

    let since = ptyOutput.length;
    writeToFx("/login\r");
    await waitForOutput(() => {
      const screen = visibleText(ptyOutput.slice(since));
      return screen.includes("vercel") && screen.includes("codex");
    }, "the /login providers");
    since = ptyOutput.length;
    writeToFx("\r");
    await waitForScreenText("api-key", since, "the vercel sign-in methods");
    since = ptyOutput.length;
    writeToFx("\x1b[B\r");
    await waitForScreenText("paste a key", since, "the api key list");
    since = ptyOutput.length;
    writeToFx("\x1b[B\r");
    await waitForScreenText("Paste or type a key", since, "the api key field");

    const beforeSubmit = await pasteEventIntoFreeformAnswer(held, question, "pasted-answer-over-key");
    await waitForScreenText("Paste or type a key", beforeSubmit, "the api key field after the answer");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "kitty paste event answers a freeform question over an open /fork list and leaves the list open",
  async () => {
    const question = "QUESTION_OVER_FORK pick one";
    const held = heldSubagentQuestion(question);
    await startFxOnPty(held.answer);
    await runMainTurnWithHeldQuestion();

    const beforeFork = ptyOutput.length;
    writeToFx("/fork\r");
    await waitForScreenText("Select a prompt to fork before", beforeFork, "the /fork list");

    const beforeSubmit = await pasteEventIntoFreeformAnswer(held, question, "pasted-answer-over-fork");
    await waitForScreenText("Select a prompt to fork before", beforeSubmit, "the /fork list after the answer");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);
