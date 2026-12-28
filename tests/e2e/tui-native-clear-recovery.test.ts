import { afterEach, describe, expect, test } from "bun:test";
import { dlopen, FFIType, ptr } from "bun:ffi";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv } from "../evals/eval-helpers";
import { waitForCondition, withoutEscapes } from "./fixtures/shared-helpers";
import { bunSpawnFx } from "./fx-spawn";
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

type PtyShellContext = {
  term: NonNullable<ReturnType<typeof Bun.spawn>["terminal"]>;
  getRow: () => number;
  clearOut: () => void;
  waitOut: (pred: (s: string) => boolean, ms?: number) => Promise<string>;
  onCsi6n: (cb: () => void) => void;
};

async function runPtyShellScenario(
  name: string,
  fn: (ctx: PtyShellContext) => Promise<void>,
): Promise<void> {
  const dir = mkdtempSync(join(tmpdir(), "fx-pty-cpr-"));
  temp_dirs.push(dir);
  mkdirSync(join(dir, ".fx"), { recursive: true });
  writeFileSync(join(dir, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const gw = startFakeGateway([fakeGatewayFinalText("READY_PTY_PROBE")], {
    models: [{ id: FAKE_GATEWAY_MODEL, type: "language" }],
  });
  let out = "";
  let cursorRow = 10;
  let waiters: Array<() => void> = [];
  const wake = () => {
    const ready = waiters;
    waiters = [];
    for (const w of ready) w();
  };
  let csiHandler: (() => void) | null = null;
  let answeredLaunch = false;
  const proc = Bun.spawn(["/bin/bash", "--norc", "--noprofile", "-i"], {
    cwd: dir,
    env: {
      PATH: process.env.PATH ?? "/usr/local/bin:/usr/bin:/bin",
      TERM: "xterm-256color",
      HOME: dir,
      PS1: "SH> ",
      AI_GATEWAY_API_KEY: "fake-pty-cpr-key",
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
    },
    terminal: {
      cols: 100,
      rows: 30,
      data(term, data) {
        const chunk = Buffer.from(data).toString("latin1");
        out += chunk;
        for (const match of chunk.matchAll(/\x1b\[(\d+);\d+H/g)) {
          cursorRow = Number(match[1]);
        }
        if (!answeredLaunch && chunk.includes("\x1b[6n")) {
          answeredLaunch = true;
          term.write(chunk.includes("\x1b[2G\x1b[6n") ? "\x1b[10;1R\x1b[10;2R" : "\x1b[10;1R");
          wake();
          return;
        }
        if (chunk.includes("\x1b[6n") && csiHandler) csiHandler();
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
        throw new Error(`[${name}] timed out waiting; tail=${JSON.stringify(out.slice(-400))}`);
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
      clearOut: () => {
        out = "";
      },
      waitOut,
      onCsi6n: (cb) => {
        csiHandler = cb;
      },
    });
  } finally {
    csiHandler = null;
    proc.kill("SIGKILL");
    await proc.exited;
    gw.stop();
  }
}

test("PTY: type-ahead behind an in-flight CPR reply reaches the shell on Ctrl+Z without leaking ;1R;2R", async () => {
  await runPtyShellScenario("same-burst-typeahead", async ({ term, getRow, waitOut, onCsi6n, clearOut }) => {
    let probes = 0;
    onCsi6n(() => {
      probes++;
      if (probes > 1) return;
      const row = getRow();
      term.write(`\x1b[${row};1R\x1b[${row};2Recho SAME_BURST_OK\r`);
    });
    clearOut();
    term.write("a\x1a");
    const s = await waitOut((o) => o.includes("SAME_BURST_OK") && o.lastIndexOf("SH> ") > o.indexOf("SAME_BURST_OK"));
    expect(probes).toBeGreaterThanOrEqual(1);
    expect(s).not.toContain(";1R");
    expect(s).not.toContain(";2R");
  });
}, 30_000);

test("PTY: silent terminal keeps backoff across fg and preserves shell type-ahead without 250 ms Ctrl+Z stalls", async () => {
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
      if (i === 0) {
        setTimeout(() => term.write("echo NO_CPR_TA_OK\r"), 35);
      }
      await waitOut((o) => o.includes("SH> "));
      latencies.push(Math.round(performance.now() - t0));
      if (i === 0) {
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

test("PTY: split CPR interrupted by Ctrl+Z drains col-2 immediately and runs trailing shell type-ahead", async () => {
  await runPtyShellScenario("split-cpr-ctrlz", async ({ term, getRow, waitOut, onCsi6n, clearOut }) => {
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
    const s = await waitOut((o) => o.includes("COL1_SPLIT_OK") && o.lastIndexOf("SH> ") > o.indexOf("COL1_SPLIT_OK"));
    expect(probes).toBeGreaterThanOrEqual(1);
    expect(performance.now() - t0).toBeLessThan(200);
    expect(s).not.toContain(";1R");
    expect(s).not.toContain(";2R");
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

describe("api key entry stays responsive on resize", () => {
  const TEST_TIMEOUT_MS = 25_000;
  const READY_TIMEOUT_MS = 6_000;
  const PAINT_TIMEOUT_MS = 2_500;
  const FOLLOWUP_TIMEOUT_MS = 1_500;
  const EXIT_TIMEOUT_MS = 5_000;
  const FRAME_END = "\x1b[?2026l";
  const THEME_NOTIFY_ON = "\x1b[?2031h";
  const SCHEME_QUERY = "\x1b[?996n";
  const OSC11_QUERY = "\x1b]11;?";
  const TERMINAL_SEQ_RE =
    /(\x1b\[\??6n|\x1b\[0?c|\x1b\[>0?c|\x1b\[>0?q|\x1b\[\?u|\x1b\[\?996n|\x1b\[\?(\d+)\$p|\x1b\[(\d+)\$p|\x1b\](10|11|12);\?(?:\x07|\x1b\\)|\x1b\[16t|\x1b\[18t|\x1b\[(\d+)G|\x1b\[(\d+);(\d+)H|\x1b\[H|\x1b7|\x1b8)/g;

  type ApiKeyPty = {
    home: string;
    crashPath: string;
    tracePath: string | null;
    answerCursorProbes: boolean;
    setColorScheme: (mode: "dark" | "light") => void;
    osc11LightReplies: () => number;
    osc11LightReplyMark: () => number;
    cursorProbeCount: () => number;
    lastProbeAt: () => number;
    markCpuBaseline: () => void;
    mark: () => number;
    rawFrom: (offset?: number) => string;
    visibleFrom: (offset?: number) => string;
    write: (data: string) => void;
    resize: (cols: number, rows: number) => void;
    waitFor: (check: () => boolean, label: string, timeoutMs?: number) => Promise<void>;
    waitForFlag: (check: () => boolean, timeoutMs: number) => Promise<boolean>;
    quitAndAssertClean: () => Promise<{
      exitCode: number | null;
      signalCode: string | null;
      crashExists: boolean;
      usedFallbackCtrlC: boolean;
      cpuMs: number | null;
      wallMs: number;
      cpuDeltaMs: number | null;
      wallDeltaMs: number;
      voluntaryCtx: number | null;
    }>;
    dispose: () => Promise<void>;
  };

  function fakeGatewayEnv(gateway: { baseUrl: string; chatUrl: string }) {
    return {
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
    };
  }

  function hasFrame(raw: string, needle?: string): boolean {
    const end = raw.lastIndexOf(FRAME_END);
    if (end < 0) return false;
    return needle === undefined ? true : withoutEscapes(raw.slice(0, end)).includes(needle);
  }

  function hasReflowedRule(pane: string, cols: number): boolean {
    const lines = pane.split("\n");
    const fullRule = "─".repeat(cols);
    const hasFull = lines.some((line) => line.includes(fullRule));
    const hasWrappedStub = lines.some((line) => /^─{1,40}$/.test(line.trim()));
    return hasFull && !hasWrappedStub;
  }

  const RUSAGE_INFO_V2 = 2;
  const CPU_DELTA_MAX_MS = 250;
  let cachedClkTck: number | null = null;
  let cachedDarwinRusage:
    | {
        procPidRusage: (pid: number, flavor: number, buffer: number) => number;
        numer: number;
        denom: number;
      }
    | "unavailable"
    | null = null;

  function procClkTck(): number {
    if (cachedClkTck !== null) return cachedClkTck;
    try {
      const raw = execFileSync("getconf", ["CLK_TCK"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
      const parsed = Number.parseInt(raw, 10);
      cachedClkTck = Number.isFinite(parsed) && parsed > 0 ? parsed : 100;
    } catch {
      cachedClkTck = 100;
    }
    return cachedClkTck;
  }

  /// Reads cumulative user+system CPU time for `pid` in milliseconds without branching on
  /// `process.platform` or invoking setuid `ps` (which fails under macOS sandbox-exec).
  /// Uses `/proc/<pid>/stat` (typically 10 ms resolution) or `proc_pid_rusage` (< 1 us resolution).
  function readProcessCpuMs(pid: number): number | null {
    if (existsSync("/proc/self/stat")) {
      try {
        const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
        const commEnd = stat.lastIndexOf(")");
        if (commEnd < 0) return null;
        const fields = stat.slice(commEnd + 2).split(" ");
        const utime = Number.parseInt(fields[11] ?? "", 10);
        const stime = Number.parseInt(fields[12] ?? "", 10);
        if (!Number.isFinite(utime) || !Number.isFinite(stime)) return null;
        return ((utime + stime) * 1_000) / procClkTck();
      } catch {
        return null;
      }
    }
    // Note: on modern macOS libSystem.B.dylib lives in the dyld shared cache, so existsSync()
    // returns false even though dlopen() succeeds (same pattern as tests/e2e/pty-session.ts).
    if (cachedDarwinRusage === null) {
      try {
        const lib = dlopen("/usr/lib/libSystem.B.dylib", {
          proc_pid_rusage: { args: [FFIType.i32, FFIType.i32, FFIType.ptr], returns: FFIType.i32 },
          mach_timebase_info: { args: [FFIType.ptr], returns: FFIType.i32 },
        }) as unknown as {
          symbols: {
            proc_pid_rusage: (pid: number, flavor: number, buffer: number) => number;
            mach_timebase_info: (info: number) => number;
          };
        };
        const tb = new Uint32Array(2);
        cachedDarwinRusage =
          lib.symbols.mach_timebase_info(ptr(tb)) === 0 && tb[1] !== 0
            ? { procPidRusage: lib.symbols.proc_pid_rusage, numer: tb[0]!, denom: tb[1]! }
            : "unavailable";
      } catch {
        cachedDarwinRusage = "unavailable";
      }
    }
    if (cachedDarwinRusage !== "unavailable") {
      const buf = new BigUint64Array(64);
      if (cachedDarwinRusage.procPidRusage(pid, RUSAGE_INFO_V2, ptr(buf)) !== 0) return null;
      // rusage_info_v2 layout: ri_uuid[16] (slots 0..1), ri_user_time (slot 2), ri_system_time (slot 3).
      const ticks = Number(buf[2]! + buf[3]!);
      return (ticks * cachedDarwinRusage.numer) / cachedDarwinRusage.denom / 1_000_000;
    }
    return null;
  }

  function cpuWithinBudget(cpuMs: number | null, wallMs: number): boolean {
    if (cpuMs === null || wallMs <= 0) return false;
    // Allow 300 ms multi-thread startup overhead plus 55% of wall time as a startup-inclusive
    // sanity bound; tight post-startup spin rejection lives in `cpuDeltaWithinBudget`.
    return cpuMs < wallMs * 0.55 + 300;
  }

  function cpuDeltaWithinBudget(cpuDeltaMs: number | null, wallDeltaMs: number): boolean {
    if (cpuDeltaMs === null || wallDeltaMs <= 0) return false;
    // Reject any >= 250 ms post-startup CPU burn so a 400 ms 100%-CPU spin always fails, while
    // keeping average post-startup utilization below 35% + 80 ms headroom.
    return cpuDeltaMs < CPU_DELTA_MAX_MS && cpuDeltaMs < wallDeltaMs * 0.35 + 80;
  }

  function wakeupsWithinBudget(voluntaryCtx: number | null, wallMs: number): boolean {
    if (voluntaryCtx === null || wallMs <= 0) return false;
    return voluntaryCtx < Math.max(5_000, (wallMs / 1_000) * 2_000);
  }

  function cpuDiag(
    cpuMs: number | null,
    wallMs: number,
    cpuDeltaMs: number | null = null,
    wallDeltaMs = 0,
    voluntaryCtx: number | null = null,
  ): string {
    const ratio = cpuMs !== null && wallMs > 0 ? (cpuMs / wallMs).toFixed(3) : "null";
    const deltaRatio = cpuDeltaMs !== null && wallDeltaMs > 0 ? (cpuDeltaMs / wallDeltaMs).toFixed(3) : "null";
    return `cpuDeltaMs=${cpuDeltaMs?.toFixed(1) ?? "null"}/${CPU_DELTA_MAX_MS} wallDeltaMs=${wallDeltaMs} deltaRatio=${deltaRatio} cpuMs=${cpuMs?.toFixed(1) ?? "null"} wallMs=${wallMs} ratio=${ratio} voluntaryCtx=${voluntaryCtx ?? "n/a"}`;
  }

  async function withApiKeyPty<T>(
    opts: { withApiKey: boolean; traceScopes?: string; geminiValidateOk?: boolean; cols?: number; rows?: number; plainGatewayEnv?: boolean },
    run: (pty: ApiKeyPty) => Promise<T>,
  ): Promise<T> {
    const home = createIsolatedTestHome();
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    mkdirSync(fxHome, { recursive: true });
    mkdirSync(workspace, { recursive: true });
    const tracePath = opts.traceScopes ? join(home, "trace.log") : null;
    const crashPath = join(fxHome, "diagnostics", "last-crash.jsonl");
    const gateway = startFakeGateway([]);
    const geminiServer = opts.geminiValidateOk
      ? Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          fetch(req) {
            const path = new URL(req.url).pathname;
            if (path.startsWith("/v1beta/models")) {
              return Response.json({ models: [{ name: "models/gemini-2.5-flash" }] });
            }
            return Response.json({ error: "not found" }, { status: 404 });
          },
        })
      : null;

    let cols = opts.cols ?? 120;
    let rows = opts.rows ?? 36;
    let output = "";
    let scanTail = "";
    let cursorRow = 1;
    let cursorCol = 1;
    let savedRow = 1;
    let savedCol = 1;
    let probeCount = 0;
    let lastProbeAtMs = 0;
    let answerCursorProbes = true;
    let colorScheme: "dark" | "light" = "dark";
    let osc11LightReplyCount = 0;
    let osc11LightReplyAt = -1;
    let cpuBaselineMs: number | null = null;
    let wallBaselineMs: number | null = null;
    const decoder = new TextDecoder();
    const startedAt = Date.now();
    let waiters: Array<() => void> = [];
    const wake = () => {
      const ready = waiters;
      waiters = [];
      for (const fn of ready) fn();
    };

    const childEnv: Record<string, string | undefined> = {
      HOME: home,
      FX_HOME: fxHome,
      TERM: "xterm-256color",
      ...(opts.plainGatewayEnv
        ? {
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_DISABLE_KEYCHAIN: "1",
          }
        : fakeGatewayEnv(gateway)),
      ...(geminiServer ? { FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}` } : {}),
      ...(opts.withApiKey ? { AI_GATEWAY_API_KEY: "test-api-key" } : {}),
      ...(tracePath ? { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: opts.traceScopes } : {}),
    };

    const proc = bunSpawnFx([], {
      cwd: workspace,
      env: fxChildEnv(childEnv),
      terminal: {
        cols,
        rows,
        data(terminal, chunk) {
          const text = typeof chunk === "string" ? chunk : decoder.decode(chunk, { stream: true });
          output += text;
          const scan = scanTail + text;
          TERMINAL_SEQ_RE.lastIndex = 0;
          let lastEnd = 0;
          for (const match of scan.matchAll(TERMINAL_SEQ_RE)) {
            const seq = match[1]!;
            lastEnd = (match.index ?? 0) + seq.length;
            if (seq === "\x1b7") {
              savedRow = cursorRow;
              savedCol = cursorCol;
            } else if (seq === "\x1b8") {
              cursorRow = savedRow;
              cursorCol = savedCol;
            } else if (seq === "\x1b[H") {
              cursorRow = 1;
              cursorCol = 1;
            } else if (match[5] !== undefined) {
              cursorCol = Math.max(1, Number.parseInt(match[5], 10));
            } else if (match[6] !== undefined && match[7] !== undefined) {
              cursorRow = Math.max(1, Number.parseInt(match[6], 10));
              cursorCol = Math.max(1, Number.parseInt(match[7], 10));
            } else if (seq === "\x1b[6n" || seq === "\x1b[?6n") {
              probeCount += 1;
              lastProbeAtMs = Date.now();
              if (answerCursorProbes) {
                terminal.write(seq === "\x1b[?6n" ? `\x1b[?${cursorRow};${cursorCol}R` : `\x1b[${cursorRow};${cursorCol}R`);
              }
            } else if (seq === "\x1b[c" || seq === "\x1b[0c") {
              terminal.write("\x1b[?62;22c");
            } else if (seq === "\x1b[>c" || seq === "\x1b[>0c") {
              terminal.write("\x1b[>1;10;0c");
            } else if (seq === "\x1b[>q" || seq === "\x1b[>0q") {
              terminal.write("\x1bP>|xterm(390)\x1b\\");
            } else if (seq === "\x1b[?u") {
              terminal.write("\x1b[?0u");
            } else if (seq === SCHEME_QUERY) {
              terminal.write(colorScheme === "light" ? "\x1b[?997;2n" : "\x1b[?997;1n");
            } else if (match[2] !== undefined) {
              terminal.write(`\x1b[?${match[2]};2$y`);
            } else if (match[3] !== undefined) {
              terminal.write(`\x1b[${match[3]};0$y`);
            } else if (match[4] !== undefined) {
              if (match[4] === "11") {
                if (colorScheme === "light") {
                  osc11LightReplyAt = output.length;
                  osc11LightReplyCount += 1;
                  terminal.write("\x1b]11;rgb:ffff/ffff/ffff\x1b\\");
                } else {
                  terminal.write("\x1b]11;rgb:0000/0000/0000\x1b\\");
                }
              } else {
                const rgb = colorScheme === "light" ? "rgb:0000/0000/0000" : "rgb:ffff/ffff/ffff";
                terminal.write(`\x1b]${match[4]};${rgb}\x1b\\`);
              }
            } else if (seq === "\x1b[16t") {
              terminal.write("\x1b[6;16;8t");
            } else if (seq === "\x1b[18t") {
              terminal.write(`\x1b[8;${rows};${cols}t`);
            }
          }
          const rem = scan.slice(lastEnd);
          const escAt = rem.lastIndexOf("\x1b");
          scanTail = escAt >= 0 && rem.length - escAt < 32 ? rem.slice(escAt) : "";
          wake();
        },
      },
    });
    void proc.exited.then(wake);

    const waitForFlag = async (check: () => boolean, timeoutMs: number): Promise<boolean> => {
      if (check()) return true;
      let timer: ReturnType<typeof setTimeout> | undefined;
      const expired = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), timeoutMs);
      });
      try {
        while (!check()) {
          if (proc.exitCode !== null || proc.signalCode !== null) return check();
          const stillWaiting = await Promise.race([
            new Promise<boolean>((resolve) => waiters.push(() => resolve(true))),
            expired,
          ]);
          if (!stillWaiting) return check();
        }
        return true;
      } finally {
        clearTimeout(timer);
      }
    };

    const waitFor = async (check: () => boolean, label: string, timeoutMs = READY_TIMEOUT_MS): Promise<void> => {
      const ok = await waitForFlag(check, timeoutMs);
      if (!ok) {
        throw new Error(
          `Timed out after ${timeoutMs} ms waiting for ${label} (exit=${proc.exitCode} sig=${proc.signalCode} probes=${probeCount} tail=${JSON.stringify(withoutEscapes(output.slice(-600)))})`,
        );
      }
    };

    let disposed = false;
    const dispose = async () => {
      if (disposed) return;
      disposed = true;
      if (proc.exitCode === null && proc.signalCode === null) {
        try {
          proc.kill("SIGKILL");
        } catch {
          // Process already exited.
        }
        await proc.exited;
      }
      try {
        proc.terminal?.close();
      } catch {
        // Terminal already closed.
      }
      geminiServer?.stop(true);
      gateway.stop();
      cleanupIsolatedTestHome(home);
    };

    const api: ApiKeyPty = {
      home,
      crashPath,
      tracePath,
      get answerCursorProbes() {
        return answerCursorProbes;
      },
      set answerCursorProbes(value: boolean) {
        answerCursorProbes = value;
      },
      setColorScheme: (mode: "dark" | "light") => {
        colorScheme = mode;
      },
      osc11LightReplies: () => osc11LightReplyCount,
      osc11LightReplyMark: () => osc11LightReplyAt,
      cursorProbeCount: () => probeCount,
      lastProbeAt: () => lastProbeAtMs,
      markCpuBaseline: () => {
        cpuBaselineMs = readProcessCpuMs(proc.pid);
        wallBaselineMs = Date.now();
      },
      mark: () => output.length,
      rawFrom: (offset = 0) => output.slice(offset),
      visibleFrom: (offset = 0) => withoutEscapes(output.slice(offset)),
      write: (data: string) => {
        proc.terminal!.write(data);
      },
      resize: (nextCols: number, nextRows: number) => {
        cols = nextCols;
        rows = nextRows;
        proc.terminal!.resize(nextCols, nextRows);
      },
      waitFor,
      waitForFlag,
      quitAndAssertClean: async () => {
        let usedFallbackCtrlC = false;
        api.write("\x15/quit\r");
        let exited = await waitForFlag(() => proc.exitCode !== null || proc.signalCode !== null, EXIT_TIMEOUT_MS);
        if (!exited) {
          usedFallbackCtrlC = true;
          api.write("\x03");
          await waitForFlag(() => proc.exitCode !== null || proc.signalCode !== null, 500);
          if (proc.exitCode === null && proc.signalCode === null) {
            api.write("\x03");
            exited = await waitForFlag(() => proc.exitCode !== null || proc.signalCode !== null, EXIT_TIMEOUT_MS);
          }
        }
        const now = Date.now();
        const usage = exited ? proc.resourceUsage() : null;
        const cpuMs = usage ? Number(usage.cpuTime.total) / 1_000 : null;
        const wallMs = now - startedAt;
        const cpuDeltaMs = cpuMs !== null && cpuBaselineMs !== null ? Math.max(0, cpuMs - cpuBaselineMs) : null;
        const wallDeltaMs = wallBaselineMs !== null ? Math.max(1, now - wallBaselineMs) : 0;
        return {
          exitCode: proc.exitCode,
          signalCode: proc.signalCode,
          crashExists: existsSync(crashPath),
          usedFallbackCtrlC,
          cpuMs,
          wallMs,
          cpuDeltaMs,
          wallDeltaMs,
          voluntaryCtx: usage ? usage.contextSwitches.voluntary : null,
        };
      },
      dispose,
    };

    try {
      return await run(api);
    } finally {
      await dispose();
    }
  }

  async function selectOnboardingGeminiKey(pty: ApiKeyPty): Promise<void> {
    for (let i = 0; i < 2; i += 1) {
      const before = pty.mark();
      pty.write("\x1b[B");
      await pty.waitFor(() => hasFrame(pty.rawFrom(before)), `onboarding Down #${i + 1}`, READY_TIMEOUT_MS);
    }
  }

  async function waitForOnboardingPicker(pty: ApiKeyPty, mark = 0, label = "onboarding picker"): Promise<void> {
    await pty.waitFor(
      () => hasFrame(pty.rawFrom(mark), "Gemini API key") && pty.visibleFrom(mark).includes("esc to set up later"),
      label,
      READY_TIMEOUT_MS,
    );
  }

  async function waitForApiKeyPrompt(
    pty: ApiKeyPty,
    mark: number,
    label = "api key prompt",
    requireEscHint = true,
  ): Promise<void> {
    await pty.waitFor(
      () =>
        hasFrame(pty.rawFrom(mark), "Paste or type") &&
        (!requireEscHint || pty.visibleFrom(mark).includes("esc cancels")),
      label,
      READY_TIMEOUT_MS,
    );
  }

  async function dismissOnboardingToComposer(pty: ApiKeyPty): Promise<void> {
    const esc1 = pty.mark();
    pty.write("\x1b");
    await waitForOnboardingPicker(pty, esc1, "return to onboarding picker");
    const esc2 = pty.mark();
    pty.write("\x1b");
    await pty.waitFor(() => hasFrame(pty.rawFrom(esc2), "run /login"), "dismiss onboarding picker", READY_TIMEOUT_MS);
  }

  async function checkMode2031Light(pty: ApiKeyPty, timeoutMs: number): Promise<boolean> {
    const beforeMark = pty.mark();
    const beforeReplies = pty.osc11LightReplies();
    const darkSgr = new Set(pty.rawFrom(0).match(/\x1b\[[0-9;]*m/g) ?? []);
    pty.setColorScheme("light");
    pty.write("\x1b[?997;2n");
    return pty.waitForFlag(() => {
      if (!pty.rawFrom(beforeMark).includes(OSC11_QUERY)) return false;
      if (pty.osc11LightReplies() <= beforeReplies) return false;
      const replyMark = pty.osc11LightReplyMark();
      if (replyMark < 0) return false;
      const afterReply = pty.rawFrom(replyMark);
      if (!hasFrame(afterReply)) return false;
      const frameEnd = afterReply.lastIndexOf(FRAME_END);
      const sgrs = afterReply.slice(0, frameEnd).match(/\x1b\[[0-9;]*m/g) ?? [];
      return sgrs.some((sgr) => !darkSgr.has(sgr));
    }, timeoutMs);
  }

  async function waitForResizePainted(
    pty: ApiKeyPty,
    cols: number,
    rows: number,
    timeoutMs: number,
    expectProbe = true,
  ): Promise<boolean> {
    const mark = pty.mark();
    const probesBefore = pty.cursorProbeCount();
    pty.resize(cols, rows);
    const ruleRe = expectProbe ? null : new RegExp(`(?<!─)─{${cols}}(?!─)`);
    return pty.waitForFlag(() => {
      const raw = pty.rawFrom(mark);
      if (!hasFrame(raw)) return false;
      if (expectProbe) return pty.cursorProbeCount() >= probesBefore + 2;
      const expanded = raw.slice(0, raw.lastIndexOf(FRAME_END)).replace(
        /([\s\S])\x1b\[(\d*)b/g,
        (_, ch: string, n: string) => ch.repeat(1 + Math.max(1, Number(n || "1"))),
      );
      return pty.cursorProbeCount() === probesBefore && ruleRe!.test(withoutEscapes(expanded));
    }, timeoutMs);
  }

  function assertExitClean(exit: Awaited<ReturnType<ApiKeyPty["quitAndAssertClean"]>>): void {
    const diag = cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx);
    expect(
      {
        crashExists: exit.crashExists,
        signalCode: exit.signalCode,
        exitCode: exit.exitCode,
        usedFallbackCtrlC: exit.usedFallbackCtrlC,
        cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
        cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
        wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
      },
      diag,
    ).toEqual({
      crashExists: false,
      signalCode: null,
      exitCode: 0,
      usedFallbackCtrlC: false,
      cpuOk: true,
      cpuDeltaOk: true,
      wakeupsOk: true,
    });
  }

  test(
    "control: inline /login api key entry masks input, cancels, resizes, switches theme, and exits cleanly",
    async () => {
      await withApiKeyPty({ withApiKey: true }, async (pty) => {
        await pty.waitFor(() => hasFrame(pty.rawFrom(), "Run /help for commands"), "initial composer");
        pty.markCpuBaseline();

        const openMark = pty.mark();
        pty.write("/login google api-key\r");
        await waitForApiKeyPrompt(pty, openMark);

        const typeMark = pty.mark();
        pty.write("abc");
        await pty.waitFor(() => hasFrame(pty.rawFrom(typeMark), "•••"), "masked api key dots");
        expect(pty.visibleFrom(typeMark)).not.toContain("abc");

        const escMark = pty.mark();
        pty.write("\x1b");
        await pty.waitFor(() => hasFrame(pty.rawFrom(escMark)), "Esc cancel frame");

        expect(await waitForResizePainted(pty, 100, 30, READY_TIMEOUT_MS)).toBe(true);

        const composerMark = pty.mark();
        pty.write("ok");
        await pty.waitFor(() => hasFrame(pty.rawFrom(composerMark), "ok"), "post-resize composer input");

        expect(await checkMode2031Light(pty, READY_TIMEOUT_MS)).toBe(true);

        const themeMark = pty.mark();
        pty.write("\x15/theme geist\r");
        await pty.waitFor(() => hasFrame(pty.rawFrom(themeMark), "theme: geist"), "theme switch notice");

        assertExitClean(await pty.quitAndAssertClean());
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "control: onboarding api key entry after settled resize masks input, cancels, switches theme, and exits cleanly",
    async () => {
      await withApiKeyPty({ withApiKey: false }, async (pty) => {
        await waitForOnboardingPicker(pty);
        pty.markCpuBaseline();
        await selectOnboardingGeminiKey(pty);

        expect(await waitForResizePainted(pty, 100, 30, READY_TIMEOUT_MS)).toBe(true);

        const openMark = pty.mark();
        pty.write("\r");
        await waitForApiKeyPrompt(pty, openMark, "onboarding api key prompt");

        const typeMark = pty.mark();
        pty.write("abc");
        await pty.waitFor(() => hasFrame(pty.rawFrom(typeMark), "•••"), "onboarding masked dots");
        expect(pty.visibleFrom(typeMark)).not.toContain("abc");

        await dismissOnboardingToComposer(pty);

        expect(await waitForResizePainted(pty, 90, 28, READY_TIMEOUT_MS)).toBe(true);
        expect(await checkMode2031Light(pty, READY_TIMEOUT_MS)).toBe(true);

        const themeMark = pty.mark();
        pty.write("/theme geist\r");
        await pty.waitFor(() => hasFrame(pty.rawFrom(themeMark), "theme: geist"), "onboarding theme switch");

        assertExitClean(await pty.quitAndAssertClean());
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "inline /login api key entry paints after resize, masks input, cancels, resizes, and switches theme",
    async () => {
      await withApiKeyPty({ withApiKey: true }, async (pty) => {
        await pty.waitFor(() => hasFrame(pty.rawFrom(), "Run /help for commands"), "initial composer");
        pty.markCpuBaseline();

        const openMark = pty.mark();
        pty.write("/login google api-key\r");
        await waitForApiKeyPrompt(pty, openMark);

        const resizePainted = await waitForResizePainted(pty, 100, 30, PAINT_TIMEOUT_MS, false);

        const typeMark = pty.mark();
        pty.write("abc");
        const maskedVisible = await pty.waitForFlag(() => hasFrame(pty.rawFrom(typeMark), "•••"), PAINT_TIMEOUT_MS);
        const noPlaintextLeak = !pty.visibleFrom(typeMark).includes("abc");

        const escMark = pty.mark();
        pty.write("\x1b");
        const escPainted = await pty.waitForFlag(() => hasFrame(pty.rawFrom(escMark)), PAINT_TIMEOUT_MS);

        const postEscResizePainted = await waitForResizePainted(pty, 90, 28, PAINT_TIMEOUT_MS);
        const mode2031Applied = await checkMode2031Light(pty, PAINT_TIMEOUT_MS);

        const themeMark = pty.mark();
        pty.write("\x15/theme geist\r");
        const themeVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(themeMark), "theme: geist"),
          PAINT_TIMEOUT_MS,
        );

        const exit = await pty.quitAndAssertClean();
        expect(
          {
            crashExists: exit.crashExists,
            signalCode: exit.signalCode,
            exitCode: exit.exitCode,
            usedFallbackCtrlC: exit.usedFallbackCtrlC,
            cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
            cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
            wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
            resizePainted,
            maskedVisible,
            noPlaintextLeak,
            escPainted,
            postEscResizePainted,
            mode2031Applied,
            themeVisible,
          },
          cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx),
        ).toEqual({
          crashExists: false,
          signalCode: null,
          exitCode: 0,
          usedFallbackCtrlC: false,
          cpuOk: true,
          cpuDeltaOk: true,
          wakeupsOk: true,
          resizePainted: true,
          maskedVisible: true,
          noPlaintextLeak: true,
          escPainted: true,
          postEscResizePainted: true,
          mode2031Applied: true,
          themeVisible: true,
        });
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "onboarding api key entry paints after resize, masks input, cancels with Ctrl+C, resizes, and switches theme",
    async () => {
      await withApiKeyPty({ withApiKey: false }, async (pty) => {
        await waitForOnboardingPicker(pty);
        pty.markCpuBaseline();
        await selectOnboardingGeminiKey(pty);

        const openMark = pty.mark();
        pty.write("\r");
        await waitForApiKeyPrompt(pty, openMark, "onboarding api key prompt");

        const resizePainted = await waitForResizePainted(pty, 100, 30, PAINT_TIMEOUT_MS, false);

        const typeMark = pty.mark();
        pty.write("abc");
        const maskedVisible = await pty.waitForFlag(() => hasFrame(pty.rawFrom(typeMark), "•••"), PAINT_TIMEOUT_MS);
        const noPlaintextLeak = !pty.visibleFrom(typeMark).includes("abc");

        const ctrlCMark = pty.mark();
        pty.write("\x03");
        const ctrlCReturnedToPicker = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(ctrlCMark), "esc to set up later"),
          PAINT_TIMEOUT_MS,
        );

        const escMark = pty.mark();
        pty.write("\x1b");
        const escDismissedPicker = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(escMark), "run /login"),
          PAINT_TIMEOUT_MS,
        );

        const postCloseResizePainted = await waitForResizePainted(pty, 90, 28, PAINT_TIMEOUT_MS);
        const mode2031Applied = await checkMode2031Light(pty, PAINT_TIMEOUT_MS);

        const themeMark = pty.mark();
        pty.write("\x15/theme geist\r");
        const themeVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(themeMark), "theme: geist"),
          PAINT_TIMEOUT_MS,
        );

        const exit = await pty.quitAndAssertClean();
        expect(
          {
            crashExists: exit.crashExists,
            signalCode: exit.signalCode,
            exitCode: exit.exitCode,
            usedFallbackCtrlC: exit.usedFallbackCtrlC,
            cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
            cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
            wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
            resizePainted,
            maskedVisible,
            noPlaintextLeak,
            ctrlCReturnedToPicker,
            escDismissedPicker,
            postCloseResizePainted,
            mode2031Applied,
            themeVisible,
          },
          cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx),
        ).toEqual({
          crashExists: false,
          signalCode: null,
          exitCode: 0,
          usedFallbackCtrlC: false,
          cpuOk: true,
          cpuDeltaOk: true,
          wakeupsOk: true,
          resizePainted: true,
          maskedVisible: true,
          noPlaintextLeak: true,
          ctrlCReturnedToPicker: true,
          escDismissedPicker: true,
          postCloseResizePainted: true,
          mode2031Applied: true,
          themeVisible: true,
        });
      });
    },
    TEST_TIMEOUT_MS,
  );

  async function runTmuxWhileOpenResizeTest(mode: "inline" | "onboarding"): Promise<void> {
    const home = createIsolatedTestHome();
    mkdirSync(join(home, ".fx"), { recursive: true });
    const stderrPath = join(home, "stderr.log");
    const pidPath = join(home, "fx.pid");
    const crashPath = join(home, ".fx", "diagnostics", "last-crash.jsonl");
    const gateway = startFakeGateway([]);
    const wrapper = `echo $$ > ${shellQuote(pidPath)}; exec ${shellQuote(FX_BIN)}`;
    const startedAt = Date.now();
    try {
      session = await TmuxSession.create({
        cmd: `/bin/sh -c ${shellQuote(wrapper)}`,
        cwd: home,
        width: 120,
        height: 36,
        remainOnExit: true,
        stderrPath,
        env: {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          FX_TEST_SKIP_ONBOARDING: undefined,
          ...(mode === "inline" ? { AI_GATEWAY_API_KEY: "test-api-key" } : { AI_GATEWAY_API_KEY: undefined }),
          VERCEL_OIDC_TOKEN: undefined,
          ...fakeGatewayEnv(gateway),
        },
      });
      if (mode === "inline") {
        await session.waitForComposer(READY_TIMEOUT_MS);
      } else {
        await session.waitForText("esc to set up later", READY_TIMEOUT_MS);
      }
      const fxPid = existsSync(pidPath) ? Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10) : Number.NaN;
      const cpuBaselineMs = Number.isFinite(fxPid) ? readProcessCpuMs(fxPid) : null;
      const wallBaselineMs = Date.now();
      if (mode === "inline") {
        await session.sendLiteral("/login google api-key");
        await session.sendKeys("Enter");
      } else {
        await session.sendKeys("Down");
        await session.waitForPane((pane) => pane.includes("› Sign in with Google"), READY_TIMEOUT_MS);
        await session.sendKeys("Down");
        await session.waitForPane((pane) => pane.includes("› Gemini API key"), READY_TIMEOUT_MS);
        await session.sendKeys("Enter");
      }
      await session.waitForText("Paste or type", READY_TIMEOUT_MS);

      session.run(["resize-window", "-t", session.name, "-x", "100", "-y", "30"], { stdio: "pipe" });
      await session.waitForPane(() => {
        const size = session!.paneSize();
        return size.cols === 100 && size.rows === 30;
      }, READY_TIMEOUT_MS);

      // Verify the 120-column horizontal divider actually reflowed to 100 columns before typing.
      const ruleReflowed = await session
        .waitForPane((pane) => hasReflowedRule(pane, 100), PAINT_TIMEOUT_MS)
        .then(() => true, () => false);

      await session.sendLiteralText("abc");
      const maskedVisible = await session
        .waitForPane((pane) => pane.includes("•••"), PAINT_TIMEOUT_MS)
        .then(() => true, () => false);
      const frozenPane = await session.capturePane();
      const noPlaintextLeak = !frozenPane.includes("abc");

      let closedOnEsc: boolean;
      if (mode === "inline") {
        await session.sendKeys("Escape");
        closedOnEsc = await session
          .waitForPane((pane) => !pane.includes("Paste or type"), PAINT_TIMEOUT_MS)
          .then(() => true, () => false);
      } else {
        await session.sendKeys("Escape");
        const backToPicker = await session
          .waitForPane((pane) => pane.includes("esc to set up later"), PAINT_TIMEOUT_MS)
          .then(() => true, () => false);
        await session.sendKeys("Escape");
        const backToComposer = await session
          .waitForPane((pane) => pane.includes("run /login"), PAINT_TIMEOUT_MS)
          .then(() => true, () => false);
        closedOnEsc = backToPicker && backToComposer;
      }

      session.run(["resize-window", "-t", session.name, "-x", "90", "-y", "28"], { stdio: "pipe" });
      await session.waitForPane(() => {
        const size = session!.paneSize();
        return size.cols === 90 && size.rows === 28;
      }, READY_TIMEOUT_MS);
      await session.sendLiteralText("ok");
      const postEscTypedVisible = await session
        .waitForPane((pane) => composerContains(pane, "ok"), PAINT_TIMEOUT_MS)
        .then(() => true, () => false);
      await session.sendKeys("C-u");

      await session.sendLiteral("/theme geist");
      await session.sendKeys("Enter");
      const themeVisible = await session
        .waitForPane((pane) => pane.includes("theme: geist"), PAINT_TIMEOUT_MS)
        .then(() => true, () => false);

      const cpuMs = Number.isFinite(fxPid) ? readProcessCpuMs(fxPid) : null;
      const wallDeltaMs = Math.max(1, Date.now() - wallBaselineMs);
      const cpuDeltaMs = cpuMs !== null && cpuBaselineMs !== null ? Math.max(0, cpuMs - cpuBaselineMs) : null;

      await session.sendLiteral("/quit");
      await session.sendKeys("Enter");
      const exited = await waitForCondition(() => session!.paneStatus().dead, EXIT_TIMEOUT_MS);
      const status = exited ? session.paneStatus() : { dead: false, status: null };
      const wallMs = Date.now() - startedAt;

      expect(
        {
          crashExists: existsSync(crashPath),
          stderr: readFileSync(stderrPath, "utf8"),
          exited: status.dead,
          exitStatus: status.status,
          cpuOk: cpuWithinBudget(cpuMs, wallMs),
          cpuDeltaOk: cpuDeltaWithinBudget(cpuDeltaMs, wallDeltaMs),
          ruleReflowed,
          maskedVisible,
          noPlaintextLeak,
          closedOnEsc,
          postEscTypedVisible,
          themeVisible,
        },
        `${cpuDiag(cpuMs, wallMs, cpuDeltaMs, wallDeltaMs)}\npane after resize+abc:\n${frozenPane}`,
      ).toEqual({
        crashExists: false,
        stderr: "",
        exited: true,
        exitStatus: 0,
        cpuOk: true,
        cpuDeltaOk: true,
        ruleReflowed: true,
        maskedVisible: true,
        noPlaintextLeak: true,
        closedOnEsc: true,
        postEscTypedVisible: true,
        themeVisible: true,
      });
    } finally {
      await session?.kill();
      session = null;
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }

  tmuxTest(
    "tmux inline /login api key entry reflows, masks input, and switches theme after resize",
    async () => {
      await runTmuxWhileOpenResizeTest("inline");
    },
    TEST_TIMEOUT_MS,
  );

  tmuxTest(
    "tmux onboarding api key entry reflows, masks input, and switches theme after resize",
    async () => {
      await runTmuxWhileOpenResizeTest("onboarding");
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "onboarding picker api key entry opened during resize cursor probe survives Esc, resize, and theme change",
    async () => {
      await withApiKeyPty({ withApiKey: false }, async (pty) => {
        await waitForOnboardingPicker(pty);
        pty.markCpuBaseline();
        await selectOnboardingGeminiKey(pty);

        // Hold cursor-probe replies so Enter enters API-key entry while the resize probe is awaiting.
        pty.answerCursorProbes = false;
        const probesBefore = pty.cursorProbeCount();
        pty.resize(100, 30);
        await pty.waitFor(() => pty.cursorProbeCount() >= probesBefore + 2, "resize cursor probe query");
        const probeSeenAt = pty.lastProbeAt();

        const openMark = pty.mark();
        pty.write("\r");
        const enterDelayMs = Date.now() - probeSeenAt;
        const promptVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(openMark), "Paste or type"),
          PAINT_TIMEOUT_MS,
        );

        const typeMark = pty.mark();
        pty.write("abc");
        const maskedVisible = await pty.waitForFlag(() => hasFrame(pty.rawFrom(typeMark), "•••"), FOLLOWUP_TIMEOUT_MS);
        const noPlaintextLeak = !pty.visibleFrom(typeMark).includes("abc");

        const esc1Mark = pty.mark();
        pty.write("\x1b");
        const esc1Painted = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(esc1Mark), "esc to set up later"),
          FOLLOWUP_TIMEOUT_MS,
        );
        const esc2Mark = pty.mark();
        pty.write("\x1b");
        const esc2Painted = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(esc2Mark), "run /login"),
          FOLLOWUP_TIMEOUT_MS,
        );

        pty.answerCursorProbes = true;
        const postEscResizePainted = await waitForResizePainted(pty, 90, 28, FOLLOWUP_TIMEOUT_MS);

        const postTypeMark = pty.mark();
        pty.write("xyz");
        const postEscTypedVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(postTypeMark), "xyz"),
          FOLLOWUP_TIMEOUT_MS,
        );

        const mode2031Applied = await checkMode2031Light(pty, FOLLOWUP_TIMEOUT_MS);

        const themeMark = pty.mark();
        pty.write("\x15/theme geist\r");
        const themeVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(themeMark), "theme: geist"),
          FOLLOWUP_TIMEOUT_MS,
        );

        const exit = await pty.quitAndAssertClean();
        expect(
          {
            crashExists: exit.crashExists,
            signalCode: exit.signalCode,
            exitCode: exit.exitCode,
            usedFallbackCtrlC: exit.usedFallbackCtrlC,
            cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
            cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
            wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
            promptVisible,
            maskedVisible,
            noPlaintextLeak,
            esc1Painted,
            esc2Painted,
            postEscResizePainted,
            postEscTypedVisible,
            mode2031Applied,
            themeVisible,
          },
          `enterDelayMs=${enterDelayMs} ${cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx)}`,
        ).toEqual({
          crashExists: false,
          signalCode: null,
          exitCode: 0,
          usedFallbackCtrlC: false,
          cpuOk: true,
          cpuDeltaOk: true,
          wakeupsOk: true,
          promptVisible: true,
          maskedVisible: true,
          noPlaintextLeak: true,
          esc1Painted: true,
          esc2Painted: true,
          postEscResizePainted: true,
          postEscTypedVisible: true,
          mode2031Applied: true,
          themeVisible: true,
        });
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "onboarding picker api key entry opened during native-clear late window keeps resize and theme responsive",
    async () => {
      // Input is no longer held during native_clear_probe, so its timeout emits no PTY byte before
      // opening the late window; synchronize on the native_clear trace line without using a sleep.
      await withApiKeyPty({ withApiKey: false, traceScopes: "native_clear" }, async (pty) => {
        await waitForOnboardingPicker(pty);
        pty.markCpuBaseline();

        pty.answerCursorProbes = false;
        const probesBefore = pty.cursorProbeCount();
        pty.write("x");
        await pty.waitFor(() => pty.cursorProbeCount() >= probesBefore + 2, "native-clear cursor probe query");
        await waitForTrace(pty.tracePath!, "native_clear_probe_timeout", READY_TIMEOUT_MS);

        const reopenMark = pty.mark();
        pty.write("\r");
        await waitForOnboardingPicker(pty, reopenMark, "reopened onboarding picker");
        await selectOnboardingGeminiKey(pty);

        const openMark = pty.mark();
        pty.write("\r");
        await waitForApiKeyPrompt(pty, openMark, "onboarding api key prompt");

        // Fail loudly if CI stalled past the late window so this test cannot silently false-pass.
        const traceAtOpen = readFileSync(pty.tracePath!, "utf8");
        expect(traceAtOpen).not.toContain("native_clear_probe_late_window_expired");

        // Start scanning strictly after API-key entry is open so a write on reopen cannot hide a
        // later re-pin, and probe mode 2031 / OSC 11 directly after closing onboarding.
        const afterOpenMark = pty.mark();

        const typeMark = pty.mark();
        pty.write("abc");
        const maskedVisible = await pty.waitForFlag(() => hasFrame(pty.rawFrom(typeMark), "•••"), PAINT_TIMEOUT_MS);
        const noPlaintextLeak = !pty.visibleFrom(typeMark).includes("abc");

        await dismissOnboardingToComposer(pty);

        pty.answerCursorProbes = true;
        // Check held mode-2031 re-arm strictly after opening (and before injecting mode 2031 below),
        // then inject mode 2031 light before resize to catch a pinned themeWritesHeld independently.
        const themeWritesReleasedAfterOpen = await pty.waitForFlag(
          () => pty.rawFrom(afterOpenMark).includes(THEME_NOTIFY_ON),
          FOLLOWUP_TIMEOUT_MS,
        );
        const mode2031BeforeResizeApplied = await checkMode2031Light(pty, FOLLOWUP_TIMEOUT_MS);

        const resizePainted = await waitForResizePainted(pty, 100, 30, PAINT_TIMEOUT_MS);

        // Toggle Ctrl+O (full transcript) and verify it opens and closes cleanly (freeze stays stuck).
        const ctrlOMark = pty.mark();
        pty.write("\x0f");
        const ctrlOOpened = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(ctrlOMark), "esc close"),
          FOLLOWUP_TIMEOUT_MS,
        );
        let ctrlOClosed = false;
        if (ctrlOOpened) {
          const ctrlOCloseMark = pty.mark();
          pty.write("\x0f");
          ctrlOClosed = await pty.waitForFlag(
            () => hasFrame(pty.rawFrom(ctrlOCloseMark), "run /login"),
            FOLLOWUP_TIMEOUT_MS,
          );
        }

        const postTypeMark = pty.mark();
        pty.write("def");
        const postTypeVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(postTypeMark), "def"),
          FOLLOWUP_TIMEOUT_MS,
        );

        const themeMark = pty.mark();
        pty.write("\x15/theme geist\r");
        const themeVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(themeMark), "theme: geist"),
          FOLLOWUP_TIMEOUT_MS,
        );

        const exit = await pty.quitAndAssertClean();
        expect(
          {
            crashExists: exit.crashExists,
            signalCode: exit.signalCode,
            exitCode: exit.exitCode,
            usedFallbackCtrlC: exit.usedFallbackCtrlC,
            cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
            cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
            wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
            maskedVisible,
            noPlaintextLeak,
            themeWritesReleasedAfterOpen,
            mode2031BeforeResizeApplied,
            resizePainted,
            ctrlOOpened,
            ctrlOClosed,
            postTypeVisible,
            themeVisible,
          },
          cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx),
        ).toEqual({
          crashExists: false,
          signalCode: null,
          exitCode: 0,
          usedFallbackCtrlC: false,
          cpuOk: true,
          cpuDeltaOk: true,
          wakeupsOk: true,
          maskedVisible: true,
          noPlaintextLeak: true,
          themeWritesReleasedAfterOpen: true,
          mode2031BeforeResizeApplied: true,
          resizePainted: true,
          ctrlOOpened: true,
          ctrlOClosed: true,
          postTypeVisible: true,
          themeVisible: true,
        });
      });
    },
    TEST_TIMEOUT_MS,
  );

  async function runGoogleApiKeySaveTest(resizeWhileOpen: boolean): Promise<void> {
    const keyPrefix = "fake-resize-save-";
    const keySuffix = "token-99";
    const fullKey = `${keyPrefix}${keySuffix}`;
    await withApiKeyPty({ withApiKey: true, geminiValidateOk: true }, async (pty) => {
      await pty.waitFor(() => hasFrame(pty.rawFrom(), "Run /help for commands"), "initial composer");
      pty.markCpuBaseline();

      const openMark = pty.mark();
      pty.write("/login google api-key\r");
      await waitForApiKeyPrompt(pty, openMark);

      const prefixMark = pty.mark();
      pty.write(keyPrefix);
      await pty.waitFor(() => hasFrame(pty.rawFrom(prefixMark), "•".repeat(keyPrefix.length)), "initial masked dots");

      const resizePainted = resizeWhileOpen ? await waitForResizePainted(pty, 100, 30, PAINT_TIMEOUT_MS, false) : true;

      const suffixMark = pty.mark();
      pty.write(keySuffix);
      const maskedAfterResize = await pty.waitForFlag(
        () => hasFrame(pty.rawFrom(suffixMark), "•".repeat(keySuffix.length)),
        PAINT_TIMEOUT_MS,
      );

      const enterMark = pty.mark();
      pty.write("\r");
      const savedNoticeVisible = await pty.waitForFlag(
        () => hasFrame(pty.rawFrom(enterMark), "Gemini API key saved."),
        READY_TIMEOUT_MS,
      );
      const switchedNoticeVisible = await pty.waitForFlag(
        () => hasFrame(pty.rawFrom(enterMark), "Switched to Google"),
        READY_TIMEOUT_MS,
      );
      const keyFilePath = join(pty.home, ".fx", "gemini-api-key");
      const savedFileMatches = existsSync(keyFilePath) && readFileSync(keyFilePath, "utf8").trim() === fullKey;
      const visibleSinceTyping = pty.visibleFrom(prefixMark);
      const noPlaintextLeak =
        !visibleSinceTyping.includes(fullKey) &&
        !visibleSinceTyping.includes(keyPrefix) &&
        !visibleSinceTyping.includes(keySuffix);

      const postSaveResizePainted = await waitForResizePainted(pty, 90, 28, PAINT_TIMEOUT_MS);
      const mode2031Applied = await checkMode2031Light(pty, PAINT_TIMEOUT_MS);

      const themeMark = pty.mark();
      pty.write("\x15/theme geist\r");
      const themeVisible = await pty.waitForFlag(
        () => hasFrame(pty.rawFrom(themeMark), "theme: geist"),
        PAINT_TIMEOUT_MS,
      );

      const exit = await pty.quitAndAssertClean();
      expect(
        {
          crashExists: exit.crashExists,
          signalCode: exit.signalCode,
          exitCode: exit.exitCode,
          usedFallbackCtrlC: exit.usedFallbackCtrlC,
          cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
          cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
          wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
          resizePainted,
          maskedAfterResize,
          savedNoticeVisible,
          switchedNoticeVisible,
          savedFileMatches,
          noPlaintextLeak,
          postSaveResizePainted,
          mode2031Applied,
          themeVisible,
        },
        cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx),
      ).toEqual({
        crashExists: false,
        signalCode: null,
        exitCode: 0,
        usedFallbackCtrlC: false,
        cpuOk: true,
        cpuDeltaOk: true,
        wakeupsOk: true,
        resizePainted: true,
        maskedAfterResize: true,
        savedNoticeVisible: true,
        switchedNoticeVisible: true,
        savedFileMatches: true,
        noPlaintextLeak: true,
        postSaveResizePainted: true,
        mode2031Applied: true,
        themeVisible: true,
      });
    });
  }

  test(
    "control: /login google api-key saves key with Enter without resize, resizes, switches theme, and exits cleanly",
    async () => {
      await runGoogleApiKeySaveTest(false);
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "saving key with Enter after resize during /login google api-key stays responsive and persists key",
    async () => {
      await runGoogleApiKeySaveTest(true);
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "opening /login google api-key directly after dismissing onboarding stays responsive on resize",
    async () => {
      const probeToken = "fake-google-probe-77";
      await withApiKeyPty({ withApiKey: false }, async (pty) => {
        await waitForOnboardingPicker(pty);
        pty.markCpuBaseline();

        const dismissMark = pty.mark();
        pty.write("\x1b");
        await pty.waitFor(() => hasFrame(pty.rawFrom(dismissMark), "run /login"), "dismiss onboarding picker");

        const openMark = pty.mark();
        pty.write("/login google api-key\r");
        await waitForApiKeyPrompt(pty, openMark, "unauthenticated /login google api-key prompt", false);

        const resizePainted = await waitForResizePainted(pty, 100, 30, PAINT_TIMEOUT_MS, false);

        const typeMark = pty.mark();
        pty.write(probeToken);
        const maskedVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(typeMark), "•".repeat(probeToken.length)),
          PAINT_TIMEOUT_MS,
        );
        const noPlaintextLeak = !pty.visibleFrom(typeMark).includes(probeToken);

        const escMark = pty.mark();
        pty.write("\x1b");
        const escPainted = await pty.waitForFlag(() => hasFrame(pty.rawFrom(escMark)), PAINT_TIMEOUT_MS);

        const postEscResizePainted = await waitForResizePainted(pty, 90, 28, PAINT_TIMEOUT_MS);
        const mode2031Applied = await checkMode2031Light(pty, PAINT_TIMEOUT_MS);

        const themeMark = pty.mark();
        pty.write("\x15/theme geist\r");
        const themeVisible = await pty.waitForFlag(
          () => hasFrame(pty.rawFrom(themeMark), "theme: geist"),
          PAINT_TIMEOUT_MS,
        );

        const exit = await pty.quitAndAssertClean();
        expect(
          {
            crashExists: exit.crashExists,
            signalCode: exit.signalCode,
            exitCode: exit.exitCode,
            usedFallbackCtrlC: exit.usedFallbackCtrlC,
            cpuOk: cpuWithinBudget(exit.cpuMs, exit.wallMs),
            cpuDeltaOk: cpuDeltaWithinBudget(exit.cpuDeltaMs, exit.wallDeltaMs),
            wakeupsOk: wakeupsWithinBudget(exit.voluntaryCtx, exit.wallMs),
            resizePainted,
            maskedVisible,
            noPlaintextLeak,
            escPainted,
            postEscResizePainted,
            mode2031Applied,
            themeVisible,
          },
          cpuDiag(exit.cpuMs, exit.wallMs, exit.cpuDeltaMs, exit.wallDeltaMs, exit.voluntaryCtx),
        ).toEqual({
          crashExists: false,
          signalCode: null,
          exitCode: 0,
          usedFallbackCtrlC: false,
          cpuOk: true,
          cpuDeltaOk: true,
          wakeupsOk: true,
          resizePainted: true,
          maskedVisible: true,
          noPlaintextLeak: true,
          escPainted: true,
          postEscResizePainted: true,
          mode2031Applied: true,
          themeVisible: true,
        });
      });
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "fixed-seed fuzz (seed=70102026) of resizes, api key entry, masking, Esc, and Ctrl+O stays responsive",
    async () => {
      let state = 70102026 >>> 0;
      const next = (limit: number) => {
        state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
        return Math.floor((state / 2 ** 32) * limit);
      };
      const sizes: ReadonlyArray<readonly [number, number]> = [
        [84, 24],
        [96, 28],
        [104, 30],
        [112, 32],
        [120, 36],
      ];
      for (const mode of ["inline", "onboarding"] as const) {
        const steps = mode === "inline" ? 10 : 8;
        await withApiKeyPty(
          { withApiKey: mode === "inline", plainGatewayEnv: true, traceScopes: "resize,native_clear,input" },
          async (pty) => {
            let view: "composer" | "picker" | "key" = mode === "inline" ? "composer" : "picker";
            let sizeIdx = 4;
            let typedLen = 0;
            let sawOpenResize = false;
            const secrets: string[] = [];
            if (mode === "inline") {
              await pty.waitFor(() => hasFrame(pty.rawFrom(), "Run /help for commands"), "fuzz initial composer");
            } else {
              await waitForOnboardingPicker(pty, 0, "fuzz initial onboarding picker");
            }
            pty.markCpuBaseline();

            for (let step = 0; step < steps; step += 1) {
              const forceOpen = !sawOpenResize && step === 1 && view !== "key";
              const forceResize = !sawOpenResize && step === 2 && view === "key";
              const op = forceOpen ? 1 : forceResize ? 0 : next(4);
              const tag = `mode=${mode} step=${step} view=${view} op=${op} trace=${pty.tracePath}`;
              if (op === 0) {
                sizeIdx = (sizeIdx + 1 + next(sizes.length - 1)) % sizes.length;
                const [c, r] = sizes[sizeIdx]!;
                const ok = await waitForResizePainted(pty, c, r, FOLLOWUP_TIMEOUT_MS, view !== "key");
                expect(ok, `resize ${c}x${r} failed (${tag})`).toBe(true);
                if (view === "key") sawOpenResize = true;
              } else if (op === 1) {
                if (view === "composer") {
                  const m = pty.mark();
                  pty.write("\x15/login google api-key\r");
                  await waitForApiKeyPrompt(pty, m, `open inline key (${tag})`, false);
                  view = "key";
                  typedLen = 0;
                } else if (view === "picker") {
                  await selectOnboardingGeminiKey(pty);
                  const m = pty.mark();
                  pty.write("\r");
                  await waitForApiKeyPrompt(pty, m, `open onboarding key (${tag})`);
                  view = "key";
                  typedLen = 0;
                } else {
                  const m = pty.mark();
                  pty.write("\x1b");
                  if (mode === "onboarding") {
                    await waitForOnboardingPicker(pty, m, `esc to picker (${tag})`);
                    view = "picker";
                  } else {
                    await pty.waitFor(() => hasFrame(pty.rawFrom(m)), `esc to composer (${tag})`, FOLLOWUP_TIMEOUT_MS);
                    view = "composer";
                  }
                  typedLen = 0;
                }
              } else if (op === 2 && view === "key") {
                const tok = `skf${mode[0]}${step}x`;
                secrets.push(tok);
                typedLen += tok.length;
                const m = pty.mark();
                pty.write(tok);
                await pty.waitFor(
                  () => hasFrame(pty.rawFrom(m), "•".repeat(typedLen)),
                  `masked dots len=${typedLen} (${tag})`,
                  FOLLOWUP_TIMEOUT_MS,
                );
              } else if (op === 3 && view === "composer") {
                const openM = pty.mark();
                pty.write("\x0f");
                await pty.waitFor(() => hasFrame(pty.rawFrom(openM), "esc close"), `open Ctrl+O (${tag})`, FOLLOWUP_TIMEOUT_MS);
                const closeM = pty.mark();
                pty.write("\x0f");
                await pty.waitFor(() => hasFrame(pty.rawFrom(closeM)), `close Ctrl+O (${tag})`, FOLLOWUP_TIMEOUT_MS);
              }
            }

            if (view === "key") {
              const m = pty.mark();
              pty.write("\x1b");
              if (mode === "onboarding") {
                await waitForOnboardingPicker(pty, m, "fuzz cleanup picker");
                view = "picker";
              } else {
                await pty.waitFor(() => hasFrame(pty.rawFrom(m)), "fuzz cleanup composer", FOLLOWUP_TIMEOUT_MS);
                view = "composer";
              }
            }
            if (view === "picker") {
              const m = pty.mark();
              pty.write("\x1b");
              await pty.waitFor(() => hasFrame(pty.rawFrom(m), "run /login"), "fuzz dismiss picker", FOLLOWUP_TIMEOUT_MS);
            }

            const allVisible = pty.visibleFrom(0);
            for (const tok of secrets) {
              expect(allVisible, `plaintext leak of ${tok} (${pty.tracePath})`).not.toContain(tok);
            }
            assertExitClean(await pty.quitAndAssertClean());
          },
        );
      }
    },
    30_000,
  );
});
