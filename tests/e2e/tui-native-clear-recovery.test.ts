import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { composerContains, FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeShellRun, shellQuote, startFakeGateway, TmuxSession, tmuxAvailable, turnSettled } from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
const PASTE_START = ["1b", "5b", "32", "30", "30", "7e"] as const;
const PASTE_END = ["1b", "5b", "32", "30", "31", "7e"] as const;
let session: TmuxSession | null = null;
const temp_dirs: string[] = [];

afterEach(async () => {
  await session?.kill();
  session = null;
  for (const dir of temp_dirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

async function waitForTrace(path: string, text: string, timeout_ms = 5_000): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < timeout_ms) {
    if (existsSync(path) && readFileSync(path, "utf8").includes(text)) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  throw new Error(`Timed out waiting for trace ${JSON.stringify(text)}`);
}

function clearPaneTerminal(active: TmuxSession): void {
  const tty = active.run(
    ["display-message", "-t", active.name, "-p", "#{pane_tty}"],
    { encoding: "utf-8" },
  ).trim();
  writeFileSync(tty, "\x1b[3J\x1b[2J\x1b[H");
}

function pacedStream(lines: string[], pause_ms: number): () => Response {
  return () => {
    const encoder = new TextEncoder();
    return new Response(new ReadableStream({
      async start(controller) {
        for (const line of lines) {
          controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "paced", delta: `${line}\n` })}\n\n`));
          await Bun.sleep(pause_ms);
        }
        controller.enqueue(encoder.encode(
          `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\ndata: [DONE]\n\n`,
        ));
        controller.close();
      },
    }), { headers: { "content-type": "text/event-stream; charset=utf-8" } });
  };
}

function textHex(text: string): string[] {
  return Array.from(new TextEncoder().encode(text), (byte) =>
    byte.toString(16).padStart(2, "0")
  );
}

tmuxTest("direct native-clear recovery resets the view and replays the held draft", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  const old_marker = "PRE_NATIVE_CLEAR_MARKER_8213";

  session = await TmuxSession.create({
    cmd: `sh -c ${shellQuote(`printf '${old_marker}\\n'; exec ${shellQuote(FX_BIN)}`)}`,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear,frame_schedule",
    },
  });
  await session.waitForComposer(10_000);

  clearPaneTerminal(session);
  await session.sendLiteral("abc");
  await waitForTrace(trace_path, "native_clear_probe requested");

  await session.waitForPane((pane) => composerContains(pane, "abc"), 10_000);
  const history = await session.captureFullScrollback();
  expect(history).not.toContain(old_marker);
  expect(history).toContain("𝒇x v");
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("native-clear recovery after a tool call keeps fx running and the tool in full history", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-tool-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeGateway([
    fakeShellRun("native_clear_tool", "echo TOOL_BEFORE_CLEAR"),
    fakeGatewayFinalText("TOOL_TURN_DONE"),
  ]);

  session = await TmuxSession.create({
    cwd: dir,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: "fake-native-clear-tool-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: "yolo",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  try {
    await session.waitForComposer(10_000);
    await session.sendLiteral("run the check");
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("TOOL_TURN_DONE", 10_000);

    clearPaneTerminal(session);
    await session.sendLiteral("abc");
    await waitForTrace(trace_path, "native_clear_recovery_requested");
    await session.waitForPane((pane) => composerContains(pane, "abc"), 10_000);

    const history = await session.captureFullScrollback();
    expect(history).not.toContain("TOOL_TURN_DONE");
    expect(history).toContain("𝒇x v");

    await session.sendKeys("C-o");
    await session.waitForText("echo TOOL_BEFORE_CLEAR", 10_000);
    await session.sendKeys("C-o");
    await session.waitForPane((pane) => composerContains(pane, "abc"), 10_000);

    expect(session.isAlive()).toBe(true);
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 30_000);

tmuxTest("direct healthy screens retain an ordinary burst without resetting", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-match-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  const old_marker = "PRE_NATIVE_MATCH_MARKER_4051";

  session = await TmuxSession.create({
    cmd: `sh -c ${shellQuote(`printf '${old_marker}\\n'; exec ${shellQuote(FX_BIN)}`)}`,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  await session.waitForComposer(10_000);

  await session.sendLiteral("abc");
  await waitForTrace(trace_path, "native_clear_probe match");
  await session.waitForPane((pane) => composerContains(pane, "abc"), 10_000);

  const history = await session.captureFullScrollback();
  expect(history).toContain(old_marker);
  expect(readFileSync(trace_path, "utf8")).not.toContain("native_clear_recovery_requested");
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("native-clear replay settles a complete paste before the next key", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-paste-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");

  session = await TmuxSession.create({
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear,input",
    },
  });
  await session.waitForComposer(10_000);

  session.sendLiteralImmediate("a");
  await waitForTrace(trace_path, "native_clear_probe requested");
  await session.sendHexBytes([
    ...PASTE_START,
    ...textHex("x"),
    ...PASTE_END,
  ]);
  await waitForTrace(trace_path, "paste end owner=composer bytes=1");

  await session.sendLiteralText("Z");
  await session.waitForPane((pane) => composerContains(pane, "axZ"), 10_000);
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("tmux leaves native-clear probing disabled and preserves ordinary input", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-tmux-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");

  session = await TmuxSession.create({
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  await session.waitForComposer(10_000);
  await session.sendLiteral("a");
  await session.waitForPane((pane) => composerContains(pane, "a"), 10_000);

  const trace = existsSync(trace_path) ? readFileSync(trace_path, "utf8") : "";
  expect(trace).not.toContain("native_clear_probe requested");
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("typing inside a healthy ctrl+o full transcript never causes a false native-clear mismatch", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-ctrl-o-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeGateway([fakeGatewayFinalText("ctrl-o probe target")]);

  session = await TmuxSession.create({
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: "fake-native-clear-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  try {
    await session.waitForComposer(10_000);

    // One completed turn so the full transcript has content to open.
    await session.sendLiteral("hello");
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("ctrl-o probe target", 10_000);

    // Control: a printable byte in the main view starts and settles the probe.
    await session.sendLiteral("a");
    await waitForTrace(trace_path, "native_clear_probe requested");
    await session.waitForPane((pane) => composerContains(pane, "a"), 10_000);

    // While the full transcript owns the alternate screen, Variant 3 probes
    // against `target=alt_full_transcript` (the alt screen's own cursor row,
    // `RULES.md` A4; pinned by "external clear while ctrl+o is open recovers
    // the alternate screen and resets on close") so a healthy Ctrl+O screen
    // never false-mismatches and typed keys still reach the composer.
    await session.sendKeys("C-o");
    await session.waitForText("esc close · pgup/pgdn scroll", 10_000);
    await session.sendLiteral("j");

    await session.sendKeys("C-o");
    await session.waitForPane((pane) => composerContains(pane, "aj"), 10_000);

    const trace = readFileSync(trace_path, "utf8");
    expect(trace).not.toContain("native_clear_probe mismatch");
    expect(trace).not.toContain("native_clear_recovery_requested");
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 30_000);

tmuxTest("external clear mid typing burst still recovers on the next key", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-midburst-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  const old_marker = "PRE_MIDBURST_CLEAR_MARKER_9102";

  session = await TmuxSession.create({
    cmd: `sh -c ${shellQuote(`printf '${old_marker}\\n'; exec ${shellQuote(FX_BIN)}`)}`,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  await session.waitForComposer(10_000);

  // Type first part of a burst and wait for its match.
  await session.sendLiteral("ab");
  await waitForTrace(trace_path, "native_clear_probe match");
  await session.waitForPane((pane) => composerContains(pane, "ab"), 10_000);

  // Immediately clear mid-burst (<2 s) and keep typing.
  clearPaneTerminal(session);
  await session.sendLiteral("cd");
  await waitForTrace(trace_path, "native_clear_recovery_requested");
  await session.waitForPane((pane) => composerContains(pane, "abcd") && pane.includes("𝒇x v"), 10_000);

  const history = await session.captureFullScrollback();
  expect(history).not.toContain(old_marker);
  expect(history).toContain("𝒇x v");
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("external clear while slash menu is open still recovers on the next menu key", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-menu-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  const old_marker = "PRE_MENU_CLEAR_MARKER_7341";

  session = await TmuxSession.create({
    cmd: `sh -c ${shellQuote(`printf '${old_marker}\\n'; exec ${shellQuote(FX_BIN)}`)}`,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  await session.waitForComposer(10_000);

  // Open `/` slash menu and wait for it to render.
  await session.sendLiteral("/");
  await session.waitForPane((pane) => composerContains(pane, "/"), 10_000);

  // Clear externally while the `/` menu is open, then type inside the menu.
  clearPaneTerminal(session);
  await session.sendLiteral("he");
  await waitForTrace(trace_path, "native_clear_recovery_requested");
  await session.waitForPane((pane) => composerContains(pane, "/he") && pane.includes("𝒇x v"), 10_000);

  const history = await session.captureFullScrollback();
  expect(history).not.toContain(old_marker);
  expect(history).toContain("𝒇x v");
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 30_000);

tmuxTest("bracketed paste comes back after the terminal turns it off under fx", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-paste-rearm-"));
  temp_dirs.push(dir);
  const home = join(dir, "home");
  const stderr_path = join(dir, "stderr.log");
  const capture_path = join(dir, "pane-output.bin");
  const paste_off = "\x1b[?2004l";
  const paste_on = "\x1b[?2004h";
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(capture_path, "");

  session = await TmuxSession.create({
    cwd: dir,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_THEME: undefined,
      TMUX: undefined,
    },
  });
  await session.waitForComposer(10_000);
  session.startPaneOutputCapture(capture_path);

  // A terminal reset, or another program's restore, turns bracketed paste off
  // and tells fx nothing. Without it, each line break in a paste presses Enter.
  const tty = session.run(
    ["display-message", "-t", session.name, "-p", "#{pane_tty}"],
    { encoding: "utf-8" },
  ).trim();
  writeFileSync(tty, paste_off);
  await session.waitForPane(() => readFileSync(capture_path, "latin1").includes(paste_off), 5_000);

  // fx turns bracketed paste on again within one 30 second interval.
  await session.waitForPane(() => {
    const bytes = readFileSync(capture_path, "latin1");
    const off = bytes.lastIndexOf(paste_off);
    return off >= 0 && bytes.indexOf(paste_on, off) > off;
  }, 40_000);
  expect(readFileSync(stderr_path, "utf8")).toBe("");
}, 60_000);

async function startResizeSession(...replies: string[][]): Promise<{ trace_path: string; stderr_path: string; stop: () => void }> {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-resize-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeGateway([
    fakeGatewayFinalText(FINISHED_LINES.join("\n\n")),
    ...replies.map((reply) => pacedStream(reply, 25)),
  ]);
  session = await TmuxSession.create({
    cwd: dir,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: "fake-native-clear-resize-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  await session.waitForComposer(10_000);
  await session.sendLiteral("first");
  await session.sendKeys("Enter");
  await session.waitForReplyAndTurnEnd(FINISHED_LINES.at(-1)!, 10_000);
  return { trace_path, stderr_path, stop: () => gateway.stop() };
}

const FINISHED_LINES = Array.from({ length: 40 }, (_, i) => `FINISHED_${String(i + 1).padStart(2, "0")}`);

// tmux tells fx the new size up to 250 ms after the window has it, so the
// cursor and the size that fx knows do not fit for a moment, as in any terminal
// that passes the size on late.
tmuxTest("dragging the window while a reply streams keeps the finished reply above it", async () => {
  const reply = Array.from({ length: 100 }, (_, i) => `DRAGGED_${String(i + 1).padStart(3, "0")}`);
  const { trace_path, stderr_path, stop } = await startResizeSession(reply);
  try {
    await session!.sendLiteral("second");
    await session!.sendKeys("Enter");
    await session!.waitForScrollbackText(reply[4], 10_000);
    for (let step = 0; step <= 24; step += 1) {
      const shrink = step < 12 ? step : 24 - step;
      await session!.resizeWindow(100 - 3 * shrink, 30 - shrink, 20);
    }
    await session!.waitForScrollbackText(reply.at(-1)!, 15_000);
    await session!.waitForStableComposer(10_000);

    const history = await session!.captureFullScrollback();
    expect(history.match(/FINISHED_\d+/g)).toEqual(FINISHED_LINES);
    expect(history.match(/DRAGGED_\d+/g)).toEqual(reply);
    expect(readFileSync(trace_path, "utf8")).not.toContain("native_clear_probe mismatch");
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    stop();
  }
}, 45_000);

tmuxTest("20 random orders of window sizes, letters, focus changes and arrow keys keep the finished reply", async () => {
  let state = 0x7443;
  const random = (limit: number) => {
    state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
    return Math.floor((state / 2 ** 32) * limit);
  };
  const replies = Array.from({ length: 20 }, (_, round) =>
    Array.from({ length: 40 }, (_, i) => `RANDOM_${round + 1}_${String(i + 1).padStart(2, "0")}`));
  const { trace_path, stderr_path, stop } = await startResizeSession(...replies);
  try {
    let rows = 30;
    let cols = 100;
    for (const [index, reply] of replies.entries()) {
      await session!.sendLiteral("next");
      await session!.sendKeys("Enter");
      await session!.waitForScrollbackText(reply[1], 10_000);
      const steps: string[] = [];
      for (let step = 0; step < 14; step += 1) {
        const pick = random(8);
        if (pick === 0) {
          await session!.sendHexBytes(["1b", "5b", random(2) === 0 ? "49" : "4f"]);
          steps.push("focus");
        } else if (pick === 1) {
          await session!.sendLiteral(String.fromCharCode(97 + random(26)));
          steps.push("letter");
        } else if (pick === 2) {
          await session!.sendKeys(["Left", "Right", "Home", "End"][random(4)]);
          steps.push("key");
        } else {
          rows = Math.max(14, Math.min(36, rows + random(9) - 4));
          cols = Math.max(60, Math.min(120, cols + random(13) - 6));
          await session!.resizeWindow(cols, rows, random(50));
          steps.push(`${cols}x${rows}`);
        }
      }
      await session!.waitForScrollbackText(reply.at(-1)!, 15_000);
      await session!.waitForPane(turnSettled, 10_000);
      const label = `round ${index + 1} ${steps.join(" ")}`;
      const history = await session!.captureFullScrollback();
      expect(history.match(/FINISHED_\d+/g), label).toEqual(FINISHED_LINES);
      expect(history.split(reply.at(-1)!).length - 1, label).toBe(1);
      expect(readFileSync(trace_path, "utf8"), label).not.toContain("native_clear_probe mismatch");
    }
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    stop();
  }
}, 120_000);

tmuxTest("external clear right before Enter recovers cleanly and keeps the submitted turn", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-enter-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeGateway([
    fakeGatewayFinalText("PRE_CLEAR_REPLY_LINE"),
    fakeGatewayFinalText("AFTER_ENTER_CLEAR_LINE_1\nAFTER_ENTER_CLEAR_LINE_2"),
  ]);

  session = await TmuxSession.create({
    cwd: dir,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: "fake-native-clear-enter-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  try {
    await session.waitForComposer(10_000);
    await session.sendLiteral("first turn");
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("PRE_CLEAR_REPLY_LINE", 10_000);

    await session.sendLiteral("second turn");
    await session.waitForPane((pane) => composerContains(pane, "second turn"), 10_000);

    clearPaneTerminal(session);
    await session.sendKeys("Enter");
    await waitForTrace(trace_path, "native_clear_recovery_requested");
    await session.waitForReplyAndTurnEnd("AFTER_ENTER_CLEAR_LINE_2", 10_000);

    const history = await session.captureFullScrollback();
    expect(history).toContain("𝒇x v");
    expect(history).toContain("second turn");
    expect(history).toContain("AFTER_ENTER_CLEAR_LINE_2");
    expect(history).not.toContain("PRE_CLEAR_REPLY_LINE");
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 30_000);

tmuxTest("external clear during local streaming recovers without needing a keystroke", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-stream-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const stream_lines = Array.from({ length: 24 }, (_, i) => `STREAM_CLEAR_${String(i + 1).padStart(2, "0")}\n`);
  const paced_stream_response = () => {
    const encoder = new TextEncoder();
    const stream = new ReadableStream({
      async start(controller) {
        for (const line of stream_lines) {
          controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "stream_1", delta: line })}\n\n`));
          await new Promise((resolve) => setTimeout(resolve, 35));
        }
        controller.enqueue(
          encoder.encode(
            `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\ndata: [DONE]\n\n`,
          ),
        );
        controller.close();
      },
    });
    return new Response(stream, { headers: { "content-type": "text/event-stream" } });
  };
  const gateway = startFakeGateway([
    fakeGatewayFinalText("PRE_STREAM_TURN_DONE"),
    paced_stream_response,
  ]);

  session = await TmuxSession.create({
    cwd: dir,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: "fake-native-clear-stream-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  try {
    await session.waitForComposer(10_000);
    await session.sendLiteral("warm up");
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("PRE_STREAM_TURN_DONE", 10_000);

    await session.sendLiteral("start stream");
    await session.sendKeys("Enter");
    await session.waitForText("STREAM_CLEAR_03", 10_000);

    clearPaneTerminal(session);
    await waitForTrace(trace_path, "native_clear_recovery_requested");
    await session.waitForReplyAndTurnEnd("STREAM_CLEAR_24", 15_000);

    const history = await session.captureFullScrollback();
    expect(history).toContain("𝒇x v");
    expect(history).toContain("start stream");
    expect(history).toContain("STREAM_CLEAR_01");
    expect(history).toContain("STREAM_CLEAR_24");
    expect(history).not.toContain("PRE_STREAM_TURN_DONE");
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 40_000);

tmuxTest("external clear while ctrl+o is open recovers the alternate screen and resets on close", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-ctrlo-open-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeGateway([fakeGatewayFinalText("CTRLO_BEFORE_CLEAR_MARKER")]);

  session = await TmuxSession.create({
    cwd: dir,
    width: 100,
    height: 30,
    stderrPath: stderr_path,
    env: {
      HOME: dir,
      AI_GATEWAY_API_KEY: "fake-native-clear-ctrlo-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  try {
    await session.waitForComposer(10_000);
    await session.sendLiteral("seed ctrlo");
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("CTRLO_BEFORE_CLEAR_MARKER", 10_000);

    await session.sendKeys("C-o");
    await session.waitForText("esc close · pgup/pgdn scroll", 10_000);

    clearPaneTerminal(session);
    await session.waitForPane((pane) => pane.trim() === "", 5_000);
    await session.sendLiteral("j");
    await session.waitForPane((pane) =>
      pane.includes("CTRLO_BEFORE_CLEAR_MARKER") && pane.includes("esc close · pgup/pgdn scroll"), 10_000);
    await session.sendKeys("C-o");
    await waitForTrace(trace_path, "native_clear_recovery_requested");
    await session.waitForPane((pane) => pane.includes("𝒇x v"), 10_000);

    const history = await session.captureFullScrollback();
    expect(history).toContain("𝒇x v");
    expect(history).not.toContain("CTRLO_BEFORE_CLEAR_MARKER");
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 30_000);

tmuxTest("Ctrl+Z and fg during local streaming keeps native-clear detection active", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-native-clear-ctrlz-"));
  temp_dirs.push(dir);
  const trace_path = join(dir, "trace.log");
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const stream_lines = Array.from({ length: 40 }, (_, i) => `CZ_STREAM_${String(i + 1).padStart(2, "0")}\n`);
  const paced_stream_response = () => {
    const encoder = new TextEncoder();
    const stream = new ReadableStream({
      async start(controller) {
        for (const line of stream_lines) {
          controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "stream_cz", delta: line })}\n\n`));
          await new Promise((resolve) => setTimeout(resolve, 25));
        }
        controller.enqueue(
          encoder.encode(
            `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\ndata: [DONE]\n\n`,
          ),
        );
        controller.close();
      },
    });
    return new Response(stream, {
      status: 200,
      headers: { "content-type": "text/event-stream; charset=utf-8" },
    });
  };
  const gateway = startFakeGateway([paced_stream_response]);

  session = await TmuxSession.create({
    cmd: "/bin/bash --norc --noprofile -i",
    cwd: dir,
    isolated: true,
    width: 100,
    height: 30,
    env: {
      HOME: dir,
      PS1: "CZ_SHELL> ",
      AI_GATEWAY_API_KEY: "fake-native-clear-ctrlz-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      TMUX: undefined,
      FX_TRACE_LOG: trace_path,
      FX_TRACE_SCOPES: "native_clear",
    },
  });
  try {
    await session.waitForText("CZ_SHELL>", 10_000);
    await session.sendText(`env -u TMUX ${shellQuote(FX_BIN)} 2>${shellQuote(stderr_path)}`);
    await session.waitForComposer(10_000);

    await session.sendLiteral("stream ctrlz");
    await session.sendKeys("Enter");
    await session.waitForText("CZ_STREAM_02", 10_000);
    await waitForTrace(trace_path, "trigger=paint");

    // Stop fx mid-stream while paint probes are active, stay stopped past the
    // 400 ms probe timeout, then resume with `fg`.
    await session.sendKeys("C-z");
    await session.waitForPane((pane) => /stopped|suspended/i.test(pane), 10_000);
    await session.sendText("sleep 0.6 && echo STOPPED_PAST_PROBE_TIMEOUT");
    await session.waitForText("STOPPED_PAST_PROBE_TIMEOUT", 10_000);

    await session.sendText("fg");
    await session.waitForReplyAndTurnEnd("CZ_STREAM_40", 15_000);
    await session.waitForStableComposer(10_000);

    // After resume, external clear + key must still probe and recover cleanly.
    clearPaneTerminal(session);
    await session.sendLiteral("z");
    await waitForTrace(trace_path, "native_clear_recovery_requested");
    await session.waitForPane((pane) => pane.includes("𝒇x v") && composerContains(pane, "z"), 10_000);
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
  }
}, 45_000);

tmuxTest("Ctrl+Z and fg at random moments of a reply lose no text and no typed key", async () => {
  const cases = 3;
  let state = 0x5800;
  const random = (limit: number) => {
    state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
    return Math.floor((state / 2 ** 32) * limit);
  };
  const lines = Array.from({ length: 120 }, (_, index) => `FZ_LINE_${String(index + 1).padStart(3, "0")}`);
  const event = (value: unknown) => `data: ${JSON.stringify(value)}\n\n`;

  for (let round = 1; round <= cases; round += 1) {
    const stops = Array.from({ length: 1 + random(3) }, () => ({
      run_ms: random(350),
      key: String.fromCharCode(97 + random(26)),
      key_at: (["before_stop", "with_fg", "after_fg"] as const)[random(3)],
      stopped_ms: random(900),
    }));
    const label = `case ${round} ${JSON.stringify(stops)}`;
    const dir = mkdtempSync(join(tmpdir(), "fx-ctrlz-random-"));
    temp_dirs.push(dir);
    const stderr_path = join(dir, "stderr.log");
    mkdirSync(join(dir, ".fx"), { recursive: true });
    writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
    const gateway = startFakeGateway([() => new Response(new ReadableStream({
      async start(controller) {
        const encoder = new TextEncoder();
        for (const line of lines) {
          controller.enqueue(encoder.encode(event({ type: "text-delta", id: "random_ctrlz", delta: `${line}\n` })));
          await Bun.sleep(25);
        }
        controller.enqueue(encoder.encode(`${event({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}data: [DONE]\n\n`));
        controller.close();
      },
    }), { headers: { "content-type": "text/event-stream; charset=utf-8" } })]);
    const active = await TmuxSession.create({
      cmd: "/bin/bash --norc --noprofile -i",
      cwd: dir,
      isolated: true,
      width: 100,
      height: 30,
      env: {
        HOME: dir,
        PS1: "FZ_SHELL> ",
        AI_GATEWAY_API_KEY: "fake-ctrlz-random-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_THEME: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        TMUX: undefined,
      },
    });
    session = active;
    try {
      const at_shell = (pane: string) => pane.trimEnd().endsWith("FZ_SHELL>");
      await active.waitForPane(at_shell, 10_000);
      await active.sendText(`env -u TMUX ${shellQuote(FX_BIN)} 2>${shellQuote(stderr_path)}`);
      await active.waitForComposer(10_000);
      await active.sendLiteral("stream random");
      await active.sendKeys("Enter");
      await active.waitForText(lines[0], 10_000);

      let draft = "";
      const drafts = (pane: string) =>
        pane.split("\n").filter((row) => row.startsWith("┃")).map((row) => row.slice(1).trim());
      for (const stop of stops) {
        await Bun.sleep(stop.run_ms);
        if (stop.key_at === "before_stop") await active.sendLiteral(stop.key);
        await active.sendKeys("C-z");
        await active.waitForPane(at_shell, 10_000);
        await Bun.sleep(stop.stopped_ms);
        await active.sendText("fg");
        if (stop.key_at === "with_fg") await active.sendLiteral(stop.key);
        if (stop.key_at !== "after_fg") draft += stop.key;
        await active.waitForPane((pane) => !at_shell(pane) && drafts(pane).includes(draft), 10_000);
        if (stop.key_at === "after_fg") {
          await active.sendLiteral(stop.key);
          draft += stop.key;
        }
      }
      await active.waitForScrollbackText(lines[lines.length - 1], 15_000);
      const pane = await active.waitForPane((text) => turnSettled(text) && drafts(text).includes(draft), 10_000);
      expect(drafts(pane), label).toEqual([draft]);
      const history = await active.captureFullScrollback();
      expect(history.match(/FZ_LINE_\d+/g), label).toEqual(lines);
      expect(readFileSync(stderr_path, "utf8"), label).toBe("");
    } finally {
      gateway.stop();
      await active.kill();
      session = null;
    }
  }
}, 60_000);

tmuxTest("key immediately followed by Ctrl+Z drains the in-flight cursor probe before the shell prompt", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-ctrlz-cpr-drain-"));
  temp_dirs.push(dir);
  const stderr_path = join(dir, "stderr.log");
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gateway = startFakeGateway([fakeGatewayFinalText("READY_FOR_CTRLZ")], {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language" }],
  });
  const active = await TmuxSession.create({
    cmd: "/bin/bash --norc --noprofile -i",
    cwd: dir,
    isolated: true,
    width: 100,
    height: 30,
    env: {
      HOME: dir,
      PS1: "FZ_SHELL> ",
      AI_GATEWAY_API_KEY: "fake-ctrlz-drain-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      TMUX: undefined,
    },
  });
  session = active;
  try {
    const at_shell = (pane: string) => pane.trimEnd().endsWith("FZ_SHELL>");
    const drafts = (pane: string) =>
      pane.split("\n").filter((row) => row.startsWith("┃")).map((row) => row.slice(1).trim());
    await active.waitForPane(at_shell, 10_000);
    await active.sendText(`env -u TMUX ${shellQuote(FX_BIN)} 2>${shellQuote(stderr_path)}`);
    await active.waitForComposer(10_000);
    await active.sendText("prime");
    await active.waitForReplyAndTurnEnd("READY_FOR_CTRLZ", 10_000);

    let draft = "";
    for (const key of ["a", "b", "c", "d", "e"]) {
      await active.sendLiteral(`${key}\x1a`);
      draft += key;
      const shellPane = await active.waitForPane((pane) => pane.trimEnd().split("\n").at(-1)?.startsWith("FZ_SHELL>") ?? false, 10_000);
      expect(shellPane.trimEnd().split("\n").at(-1)).toBe("FZ_SHELL>");
      expect(shellPane).not.toContain(";1R");
      expect(shellPane).not.toContain(";2R");
      await active.sendText("fg");
      await active.waitForPane((pane) => !at_shell(pane) && drafts(pane).includes(draft), 10_000);
    }
    expect(readFileSync(stderr_path, "utf8")).toBe("");
  } finally {
    gateway.stop();
    await active.kill();
    session = null;
  }
}, 60_000);

const ZSH_BIN = ["/bin/zsh", "/usr/bin/zsh"].find((candidate) => existsSync(candidate));

function stripAnsiForPromptCheck(text: string): string {
  return text
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
    .replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, "");
}

type PtyShellContext = {
  term: NonNullable<ReturnType<typeof Bun.spawn>["terminal"]>;
  getRow: () => number;
  getOut: () => string;
  clearOut: () => void;
  waitOut: (pred: (s: string) => boolean, ms?: number) => Promise<string>;
  onCsi6n: (cb: (() => void) | null) => void;
  tracePath: string;
};

async function runPtyShellScenario(
  name: string,
  fn: (ctx: PtyShellContext) => Promise<void>,
  options?: { shell?: "bash" | "zsh" },
): Promise<void> {
  const shellCmd = options?.shell === "zsh"
    ? [ZSH_BIN ?? "/bin/zsh", "-f", "-i"]
    : ["/bin/bash", "--norc", "--noprofile", "-i"];
  const dir = mkdtempSync(join(tmpdir(), "fx-pty-cpr-"));
  temp_dirs.push(dir);
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const tracePath = join(dir, "trace.log");
  const gw = startFakeGateway([fakeGatewayFinalText("READY_PTY_PROBE")], {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language" }],
  });
  let out = "";
  let cursorRow = 10;
  let scanBuf = "";
  let waiters: Array<() => void> = [];
  const wake = () => {
    const ready = waiters;
    waiters = [];
    for (const w of ready) w();
  };
  let csiHandler: (() => void) | null = null;
  let answeredLaunch = false;
  const proc = Bun.spawn(shellCmd, {
    cwd: dir,
    env: {
      PATH: process.env.PATH ?? "/usr/local/bin:/usr/bin:/bin",
      SHELL: shellCmd[0],
      TERM: "xterm-256color",
      HOME: dir,
      FX_HOME: join(dir, ".fx"),
      TMPDIR: dir,
      PS1: "SH> ",
      AI_GATEWAY_API_KEY: "fake-pty-cpr-key",
      FX_DISABLE_KEYCHAIN: "1",
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "native_clear",
    },
    terminal: {
      cols: 100,
      rows: 30,
      data(term, data) {
        const chunk = Buffer.from(data).toString("latin1");
        out += chunk;
        const updateCursorRow = (segment: string) => {
          for (const match of segment.matchAll(/\x1b\[(\d+);\d+H/g)) {
            cursorRow = Number(match[1]);
          }
        };
        scanBuf += chunk;
        while (true) {
          const idx = scanBuf.indexOf("\x1b[6n");
          if (idx === -1) {
            updateCursorRow(scanBuf);
            scanBuf = scanBuf.slice(-16);
            break;
          }
          updateCursorRow(scanBuf.slice(0, idx));
          const pre = scanBuf.slice(Math.max(0, idx - 8), idx);
          const isSecond = pre.endsWith("\x1b[2G");
          const isFirst = pre.endsWith("\x1b[1G") || scanBuf.slice(idx + 4, idx + 8) === "\x1b[2G";
          scanBuf = scanBuf.slice(idx + 4);
          if (!answeredLaunch) {
            if (isSecond) continue;
            answeredLaunch = true;
            term.write(isFirst ? "\x1b[10;1R\x1b[10;2R" : "\x1b[10;1R");
          } else if ((isSecond || !isFirst) && csiHandler) {
            csiHandler();
          }
        }
        wake();
      },
    },
  });
  const term = proc.terminal!;
  const waitOut = async (pred: (s: string) => boolean, ms = 10_000): Promise<string> => {
    const deadline = Date.now() + ms;
    while (true) {
      if (pred(out)) return out;
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        throw new Error(`[${name}] timed out waiting (trace=${tracePath}); tail=${JSON.stringify(out.slice(-400))}`);
      }
      await new Promise<void>((resolve) => {
        const timer = setTimeout(() => {
          waiters = waiters.filter((w) => w !== onWake);
          resolve();
        }, Math.min(remaining, 50));
        const onWake = () => {
          clearTimeout(timer);
          resolve();
        };
        waiters.push(onWake);
      });
    }
  };
  try {
    await waitOut((s) => s.includes("SH> "));
    out = "";
    term.write(`${shellQuote(FX_BIN)}\r`);
    await waitOut((s) => s.includes("Run /help for commands") && s.includes("\x1b[?25h"));
    csiHandler = () => {
      term.write(`\x1b[${cursorRow};1R\x1b[${cursorRow};2R`);
    };
    term.write("prime\r");
    await waitOut((s) => s.includes("READY_PTY_PROBE"));
    // Wait until the post-turn idle composer frame settles before starting the scenario.
    await waitOut((s) => s.includes("READY_PTY_PROBE") && s.lastIndexOf("\x1b[?25h") > s.indexOf("READY_PTY_PROBE"));
    out = "";
    await fn({
      term,
      getRow: () => cursorRow,
      getOut: () => out,
      clearOut: () => {
        out = "";
      },
      waitOut,
      onCsi6n: (cb) => {
        csiHandler = cb;
      },
      tracePath,
    });
  } finally {
    csiHandler = null;
    proc.kill("SIGKILL");
    await proc.exited;
    gw.stop();
  }
}

test("PTY: trailing queued input behind an in-flight CPR reply is flushed on Ctrl+Z without leaking ;1R;2R", async () => {
  await runPtyShellScenario("same-burst-typeahead", async ({ term, getRow, waitOut, onCsi6n, clearOut, tracePath }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
      if (probes > 1) return;
      const row = getRow();
      term.write(`\x1b[${row};1R\x1b[${row};2Recho SAME_BURST_OK\r`);
    });
    clearOut();
    term.write("a\x1a");
    await waitOut((o) => o.includes("SH> "));
    term.write("echo PROMPT_READY_OK\r");
    const s = await waitOut((o) => {
      const v = stripAnsiForPromptCheck(o);
      const idx = v.indexOf("PROMPT_READY_OK");
      return idx !== -1 && v.lastIndexOf("SH> ") > idx;
    });
    const visible = stripAnsiForPromptCheck(s);
    expect(probes, `trace=${tracePath}`).toBeGreaterThanOrEqual(1);
    expect(visible, `trace=${tracePath}`).not.toContain("SAME_BURST_OK");
    expect(s, `trace=${tracePath}`).not.toContain(";1R");
    expect(s, `trace=${tracePath}`).not.toContain(";2R");
  });
}, 30_000);

test("PTY: silent terminal keeps backoff across fg without 250 ms Ctrl+Z stalls", async () => {
  await runPtyShellScenario("silent-terminal-backoff", async ({ term, waitOut, onCsi6n, clearOut }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
    });
    const latencies: number[] = [];
    for (let i = 0; i < 4; i++) {
      clearOut();
      const t0 = performance.now();
      term.write("a\x1a");
      await waitOut((o) => o.includes("SH> "));
      latencies.push(Math.round(performance.now() - t0));
      if (i === 0) {
        term.write("echo NO_CPR_TA_OK\r");
        await waitOut((o) => o.includes("NO_CPR_TA_OK") && o.lastIndexOf("SH> ") > o.indexOf("NO_CPR_TA_OK"));
      }
      clearOut();
      term.write("fg\r");
      await waitOut((o) => o.includes("\x1b[?25h"));
    }
    expect(probes).toBeGreaterThanOrEqual(1);
    expect(latencies[0]).toBeLessThan(120);
    for (const dt of latencies.slice(1)) {
      expect(dt).toBeLessThan(80);
    }
  });
}, 30_000);

test("PTY: split CPR interrupted by Ctrl+Z drains col-2 immediately and flushes trailing queued input", async () => {
  await runPtyShellScenario("split-cpr-ctrlz", async ({ term, getRow, waitOut, onCsi6n, clearOut, tracePath }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
      if (probes > 1) return;
      const row = getRow();
      term.write(`\x1b[${row};1R`);
      setTimeout(() => {
        term.write("\x1a");
        setTimeout(() => term.write(`\x1b[${row};2Recho COL1_SPLIT_OK\r`), 3);
      }, 5);
    });
    clearOut();
    const t0 = performance.now();
    term.write("x");
    await waitOut((o) => o.includes("SH> "));
    const elapsed = performance.now() - t0;
    term.write("echo AFTER_SPLIT_OK\r");
    const s = await waitOut((o) => {
      const v = stripAnsiForPromptCheck(o);
      const idx = v.indexOf("AFTER_SPLIT_OK");
      return idx !== -1 && v.lastIndexOf("SH> ") > idx;
    });
    const visible = stripAnsiForPromptCheck(s);
    expect(probes, `trace=${tracePath}`).toBeGreaterThanOrEqual(1);
    expect(elapsed, `trace=${tracePath}`).toBeLessThan(200);
    expect(visible, `trace=${tracePath}`).not.toContain("COL1_SPLIT_OK");
    expect(s, `trace=${tracePath}`).not.toContain(";1R");
    expect(s, `trace=${tracePath}`).not.toContain(";2R");
  });
}, 30_000);

test("PTY: queued or delayed bracketed paste arriving during suspend drain never executes in the shell", async () => {
  for (const delayMs of [0, 80] as const) {
    await runPtyShellScenario(`paste-during-drain-${delayMs}ms`, async ({ term, waitOut, onCsi6n, clearOut }) => {
      let probes = 0;
      onCsi6n(() => {
        probes++;
        if (probes > 1) return;
        // Inject the bracketed paste opener during the suspend probe drain,
        // and send the multiline body immediately or 80 ms later (chunked paste).
        term.write("\x1b[200~");
        const body = "echo PASTE_EXEC_SENTINEL_1\necho PASTE_EXEC_SENTINEL_2\n\x1b[201~";
        if (delayMs === 0) {
          term.write(body);
        } else {
          setTimeout(() => term.write(body), delayMs);
        }
      });
      clearOut();
      term.write("a\x1a");
      // fx cancels the suspend and absorbs the multiline paste into its composer;
      // wait until the pasted text renders inside fx, then exit cleanly and verify bash ran none of it.
      const inFx = await waitOut((o) => o.includes("PASTE_EXEC_SENTINEL_2") || o.includes("SH> "));
      expect(inFx).not.toContain("SH> ");
      // Now exit fx cleanly and confirm bash is idle and never executed the pasted lines.
      clearOut();
      term.write("\x03\x03");
      await waitOut((o) => o.includes("SH> "));
      term.write("echo SHELL_IDLE_OK\r");
      const s = await waitOut((o) => o.includes("SHELL_IDLE_OK") && o.lastIndexOf("SH> ") > o.indexOf("SHELL_IDLE_OK"));
      expect(probes).toBeGreaterThanOrEqual(1);
      expect(s).not.toContain("PASTE_EXEC_SENTINEL_1");
      expect(s).not.toContain("PASTE_EXEC_SENTINEL_2");
    });
  }
}, 45_000);

test("PTY: type-ahead arriving inside the drain window is never truncated into a broken shell command", async () => {
  await runPtyShellScenario("typeahead-inside-drain", async ({ term, waitOut, onCsi6n, clearOut }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
    });
    clearOut();
    term.write("a\x1a");
    setTimeout(() => term.write("echo MID5_INTACT_OK\r"), 5);
    await waitOut((o) => o.includes("SH> "));
    term.write("echo AFTER_DRAIN_OK\r");
    const s = await waitOut((o) => o.includes("AFTER_DRAIN_OK") && o.lastIndexOf("SH> ") > o.indexOf("AFTER_DRAIN_OK"));
    expect(probes).toBeGreaterThanOrEqual(1);
    // Type-ahead either ran intact or was flushed via TCIFLUSH; never truncated (`cho`).
    expect(s).not.toContain("cho MID5_INTACT_OK");
    expect(s).not.toContain("command not found");
  });
}, 30_000);

test("PTY: 30 ms and 50 ms RTT terminals drain in-flight cursor probes on Ctrl+Z without leaking ;1R;2R", async () => {
  for (const rttMs of [30, 50] as const) {
    await runPtyShellScenario(`rtt-${rttMs}ms-no-leak`, async ({ term, getRow, waitOut, onCsi6n, clearOut }) => {
      let count = 0;
      onCsi6n(() => {
        count++;
        const row = getRow();
        setTimeout(() => term.write(`\x1b[${row};1R\x1b[${row};2R`), rttMs);
      });
      // Calibrate last_rtt_ms on a healthy probe first.
      term.write("z");
      await waitOut(() => count >= 1);
      await new Promise<void>((r) => setTimeout(r, rttMs + 40));
      clearOut();
      term.write("a\x1a");
      await waitOut((o) => o.includes("SH> "));
      // Wait past rttMs so any unleaked CPR reply would have reached the shell prompt.
      await new Promise<void>((r) => setTimeout(r, rttMs + 30));
      term.write("echo RTT_CLEAN_OK\r");
      const s = await waitOut((o) => o.includes("RTT_CLEAN_OK") && o.lastIndexOf("SH> ") > o.indexOf("RTT_CLEAN_OK"));
      expect(count).toBeGreaterThanOrEqual(2);
      expect(s).not.toContain(";1R");
      expect(s).not.toContain(";2R");
    });
  }
}, 45_000);

test("PTY: /exit, Ctrl+C, and Ctrl+D drain in-flight cursor probes before handing the terminal back", async () => {
  for (const kind of ["slash_exit", "ctrl_c", "ctrl_d"] as const) {
    await runPtyShellScenario(`exit-${kind}`, async ({ term, getRow, waitOut, onCsi6n, clearOut }) => {
      let probes = 0;
      onCsi6n(() => {
        probes++;
        if (probes > 1) return;
        const row = getRow();
        setTimeout(() => term.write(`\x1b[${row};1R\x1b[${row};2R`), 4);
      });
      clearOut();
      if (kind === "slash_exit") {
        term.write("/exit\r");
      } else if (kind === "ctrl_c") {
        term.write("a\x03\x03");
      } else {
        term.write("a\x15\x04");
      }
      const s = await waitOut((o) => o.includes("SH> "));
      expect(probes).toBeGreaterThanOrEqual(1);
      expect(s).not.toContain(";1R");
      expect(s).not.toContain(";2R");
    });
  }
}, 45_000);

test("PTY: flushes trailing queued input after cursor probe completes on Ctrl+Z", async () => {
  const shells: Array<"bash" | "zsh"> = ZSH_BIN ? ["bash", "zsh"] : ["bash"];
  for (const shell of shells) {
    await runPtyShellScenario(
      `flush-paste-after-cpr-${shell}`,
      async ({ term, getRow, waitOut, onCsi6n, clearOut, tracePath }) => {
        let probes = 0;
        onCsi6n(() => {
          probes++;
          if (probes > 1) return;
          const row = getRow();
          term.write(`\x1b[${row};1R\x1b[${row};2R\x1b[200~line1\necho MARKER_TRAIL_${shell.toUpperCase()}\n\x1b[201~`);
        });
        clearOut();
        term.write("a\x1a");
        await waitOut((o) => o.includes("SH> "));
        term.write("echo MARKER_AFTER_CLEAN\r");
        const raw = await waitOut((o) => {
          const v = stripAnsiForPromptCheck(o);
          const idx = v.indexOf("MARKER_AFTER_CLEAN");
          return idx !== -1 && v.lastIndexOf("SH> ") > idx;
        });
        const visible = stripAnsiForPromptCheck(raw);
        expect(probes, `trace=${tracePath}`).toBeGreaterThanOrEqual(1);
        expect(visible, `shell=${shell} trace=${tracePath}`).not.toContain(`MARKER_TRAIL_${shell.toUpperCase()}`);
        expect(visible, `shell=${shell} trace=${tracePath}`).not.toContain("line1");
        expect(raw, `shell=${shell} trace=${tracePath}`).not.toContain(";1R");
        expect(raw, `shell=${shell} trace=${tracePath}`).not.toContain(";2R");
        onCsi6n(() => term.write(`\x1b[${getRow()};1R\x1b[${getRow()};2R`));
        clearOut();
        term.write("fg\r");
        await waitOut((o) => o.includes("\x1b[?25h"));
      },
      { shell },
    );
  }
}, 45_000);

test("PTY: bare Ctrl+Z with no active probe flushes queued trailing input and bracketed paste", async () => {
  const shells: Array<"bash" | "zsh"> = ZSH_BIN ? ["bash", "zsh"] : ["bash"];
  for (const shell of shells) {
    for (const kind of ["plain", "paste"] as const) {
      await runPtyShellScenario(
        `bare-ctrlz-flush-${shell}-${kind}`,
        async ({ term, getRow, waitOut, onCsi6n, clearOut, tracePath }) => {
          let probes = 0;
          onCsi6n(() => {
            probes++;
          });
          clearOut();
          const marker = `MARKER_BARE_${shell.toUpperCase()}_${kind.toUpperCase()}`;
          // Keep the burst within one atomic PTY write (below macOS 1024-byte
          // TTYHOG) so the PTY master never delivers the tail after tcflush/SIGTSTP.
          const trailer = kind === "paste"
            ? `\x1b[200~line1\necho ${marker}\n\x1b[201~`
            : `echo ${marker}\n`;
          term.write(`\x1a${trailer}`);
          await waitOut((o) => o.includes("SH> "));
          term.write("echo MARKER_BARE_CLEAN\r");
          const raw = await waitOut((o) => {
            const v = stripAnsiForPromptCheck(o);
            const idx = v.indexOf("MARKER_BARE_CLEAN");
            return idx !== -1 && v.lastIndexOf("SH> ") > idx;
          });
          const visible = stripAnsiForPromptCheck(raw);
          expect(probes, `shell=${shell} kind=${kind} trace=${tracePath}`).toBe(0);
          expect(visible, `shell=${shell} kind=${kind} trace=${tracePath}`).not.toContain(marker);
          onCsi6n(() => term.write(`\x1b[${getRow()};1R\x1b[${getRow()};2R`));
          clearOut();
          term.write("fg\r");
          await waitOut((o) => o.includes("\x1b[?25h"));
        },
        { shell },
      );
    }
  }
}, 60_000);

test("PTY: no-type-ahead Ctrl+Z with in-flight CPR drains cleanly and resumes on fg", async () => {
  await runPtyShellScenario("ctrlz-no-typeahead-resume", async ({ term, getRow, waitOut, onCsi6n, clearOut, tracePath }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
      const row = getRow();
      term.write(`\x1b[${row};1R\x1b[${row};2R`);
    });
    clearOut();
    term.write("a\x1a");
    await waitOut((o) => o.includes("SH> "));
    term.write("echo MARKER_IDLE_OK\r");
    const raw = await waitOut((o) => {
      const v = stripAnsiForPromptCheck(o);
      const idx = v.indexOf("MARKER_IDLE_OK");
      return idx !== -1 && v.lastIndexOf("SH> ") > idx;
    });
    expect(probes, `trace=${tracePath}`).toBeGreaterThanOrEqual(1);
    expect(raw, `trace=${tracePath}`).not.toContain(";1R");
    expect(raw, `trace=${tracePath}`).not.toContain(";2R");
    clearOut();
    term.write("fg\r");
    await waitOut((o) => o.includes("\x1b[?25h"));
  });
}, 30_000);

test("PTY: Ctrl+D exit with in-flight cursor probe and delayed bracketed paste leaves shell idle", async () => {
  await runPtyShellScenario("ctrld-delayed-paste", async ({ term, waitOut, onCsi6n, clearOut, tracePath }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
      if (probes > 1) return;
      term.write("\x1b[200~");
      setTimeout(() => {
        term.write("line1\necho MARKER_EXIT_PASTE\n\x1b[201~");
      }, 40);
    });
    clearOut();
    term.write("a\x15\x04");
    await waitOut((o) => o.includes("SH> "));
    term.write("echo MARKER_EXIT_CLEAN\r");
    const raw = await waitOut((o) => {
      const v = stripAnsiForPromptCheck(o);
      const idx = v.indexOf("MARKER_EXIT_CLEAN");
      return idx !== -1 && v.lastIndexOf("SH> ") > idx;
    });
    const visible = stripAnsiForPromptCheck(raw);
    expect(probes, `trace=${tracePath}`).toBeGreaterThanOrEqual(1);
    expect(visible, `trace=${tracePath}`).not.toContain("MARKER_EXIT_PASTE");
    expect(raw, `trace=${tracePath}`).not.toContain(";1R");
    expect(raw, `trace=${tracePath}`).not.toContain(";2R");
  });
}, 30_000);

test("PTY: randomized Ctrl+Z suspend trials flush trailing queued bytes across shells and probe timings", async () => {
  const shells: Array<"bash" | "zsh"> = ZSH_BIN ? ["bash", "zsh"] : ["bash"];
  const trailerKinds = ["plain", "multiline_paste", "partial_opener", "empty"] as const;
  const nextRand = (state: { v: number }) => {
    state.v = (Math.imul(state.v, 1664525) + 1013904223) >>> 0;
    return state.v;
  };
  const seeds = 24;
  for (let seed = 0; seed < seeds; seed++) {
    const rng = { v: (0x5a170001 + seed * 7919) >>> 0 };
    const shell = shells[nextRand(rng) % shells.length];
    const withProbe = seed < 12 ? true : seed < 20 ? false : (nextRand(rng) & 1) === 1;
    const cprDelayMs = withProbe ? nextRand(rng) % 26 : 0;
    const trailerKind = trailerKinds[seed < 8 ? seed % trailerKinds.length : nextRand(rng) % trailerKinds.length];
    const marker = `MARKER_FUZZ_${seed}`;
    const doneMarker = `MARKER_FUZZ_DONE_${seed}`;
    const label = `seed=${seed} shell=${shell} withProbe=${withProbe} cprDelayMs=${cprDelayMs} trailer=${trailerKind}`;

    await runPtyShellScenario(
      `fuzz-${seed}`,
      async ({ term, getRow, waitOut, onCsi6n, clearOut, tracePath }) => {
        let mode: "idle" | "calibrate" | "trial" | "resume" = "idle";
        let trialProbes = 0;
        let calProbes = 0;
        let calDone = false;
        let scheduledWrite: ReturnType<typeof setTimeout> | null = null;
        const makeTrailer = () => {
          if (trailerKind === "empty") return "";
          if (trailerKind === "plain") {
            return `echo ${marker}\r`;
          }
          if (trailerKind === "multiline_paste") {
            return `\x1b[200~l1\necho ${marker}\n\x1b[201~`;
          }
          return "\x1b[20";
        };

        onCsi6n(() => {
          const row = getRow();
          if (mode === "calibrate") {
            calProbes++;
            setTimeout(() => {
              term.write(`\x1b[${row};1R\x1b[${row};2R`);
              calDone = true;
            }, 35);
          } else if (mode === "trial") {
            trialProbes++;
            if (trialProbes > 1) return;
            const reply = `\x1b[${row};1R\x1b[${row};2R${makeTrailer()}`;
            if (cprDelayMs === 0) {
              term.write(reply);
            } else {
              scheduledWrite = setTimeout(() => {
                term.write(reply);
              }, cprDelayMs);
            }
          } else if (mode === "resume") {
            term.write(`\x1b[${row};1R\x1b[${row};2R`);
          }
        });

        try {
          if (withProbe && cprDelayMs > 0) {
            // Calibrate last_rtt_ms to ~35 ms so leaveProbeDrainTimeoutMs() (~70 ms)
            // stays comfortably above cprDelayMs (<= 25 ms).
            mode = "calibrate";
            term.write("z");
            await waitOut(() => calProbes >= 1 && calDone);
            await new Promise<void>((r) => setTimeout(r, 25));
          }

          mode = "trial";
          clearOut();
          if (withProbe) {
            term.write("a\x1a");
          } else {
            term.write(`\x1a${makeTrailer()}`);
          }
          await waitOut((o) => o.includes("SH> "), 5_000);
          term.write(`echo ${doneMarker}\r`);
          const raw = await waitOut((o) => {
            const v = stripAnsiForPromptCheck(o);
            const idx = v.indexOf(doneMarker);
            return idx !== -1 && v.lastIndexOf("SH> ") > idx;
          }, 5_000);
          const visible = stripAnsiForPromptCheck(raw);
          const beforeDone = visible.slice(0, visible.indexOf(doneMarker));
          // Exclude the suspend banner (`[1]+ Stopped ...` / `zsh: suspended ...`)
          // so digits inside the resolved binary path cannot match `"20"`.
          const promptIdx = beforeDone.indexOf("SH> ");
          const afterPromptBeforeDone = promptIdx === -1 ? beforeDone : beforeDone.slice(promptIdx + 4);
          if (
            (withProbe && trialProbes < 1) ||
            visible.includes(marker) ||
            raw.includes(";1R") ||
            raw.includes(";2R") ||
            (trailerKind === "partial_opener" && afterPromptBeforeDone.includes("20"))
          ) {
            throw new Error(
              `fuzz trial failed: ${label} trialProbes=${trialProbes} trace=${tracePath} tail=${JSON.stringify(raw.slice(-400))}`,
            );
          }
          mode = "resume";
          clearOut();
          term.write("fg\r");
          await waitOut((o) => o.includes("\x1b[?25h"), 5_000);
        } finally {
          if (scheduledWrite) clearTimeout(scheduledWrite);
        }
      },
      { shell },
    );
  }
}, 120_000);
