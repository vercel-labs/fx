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
    // `RULES.md` R1.8; pinned by "external clear while ctrl+o is open recovers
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
