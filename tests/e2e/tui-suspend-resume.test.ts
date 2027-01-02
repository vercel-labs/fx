import { afterAll, afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  TEST_TMUX_SERVER,
  TmuxSession,
  tmuxAvailable,
  tmuxStatus,
} from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
const TIMEOUT_MS = 15_000;
const sessions = new Set<TmuxSession>();
const tempDirs: string[] = [];

afterEach(async () => {
  for (const s of [...sessions]) {
    sessions.delete(s);
    await s.kill().catch(() => {});
  }
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

afterAll(() => {
  tmuxStatus(["kill-server"], { server: TEST_TMUX_SERVER });
});

function createEnvDir(prompt: string) {
  const root = mkdtempSync(join(tmpdir(), "fx-suspend-resume-"));
  tempDirs.push(root);
  const home = join(root, "home");
  const workspace = join(root, "ws");
  const trace = join(root, "trace.log");
  const stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  writeFileSync(join(home, ".zshrc"), `PROMPT="${prompt}"\nRPROMPT=""\nsetopt NO_BEEP MONITOR\n`);
  writeFileSync(join(home, ".bashrc"), `PS1="${prompt}"\nset -m\n`);
  return { root, home, workspace, trace, stderr };
}

function historySize(session: TmuxSession): number {
  return Number(
    session.run(["display-message", "-t", session.name, "-p", "#{history_size}"], { encoding: "utf-8" }).trim(),
  );
}

function paneStats(pane: string, composerPattern?: RegExp) {
  const lines = pane.replace(/\n$/, "").split("\n");
  const nonEmpty: number[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    if (lines[i]!.trimEnd().length > 0) nonEmpty.push(i + 1);
  }
  const pat = composerPattern ?? /^[ \t]*┃/;
  let composerRow = 0;
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    if (pat.test(lines[i]!)) {
      composerRow = i + 1;
      break;
    }
  }
  const aboveComposer = nonEmpty.filter((r) => r < composerRow).length;
  return { lines, nonEmpty, composerRow, aboveComposer };
}

function traceLength(path: string): number {
  return existsSync(path) ? readFileSync(path, "utf8").length : 0;
}

async function waitForTraceSince(path: string, offset: number, needle: string, timeoutMs = TIMEOUT_MS): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(path) && readFileSync(path, "utf8").slice(offset).includes(needle)) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for trace ${JSON.stringify(needle)} in ${path}`);
}

async function waitStablePane(session: TmuxSession, quietMs = 80, timeoutMs = TIMEOUT_MS): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  let prev = await session.capturePane();
  let since = Date.now();
  while (Date.now() < deadline) {
    await Bun.sleep(25);
    const cur = await session.capturePane();
    if (cur !== prev) {
      prev = cur;
      since = Date.now();
    } else if (Date.now() - since >= quietMs) {
      return cur;
    }
  }
  return prev;
}

const isIdleComposer = (pane: string) =>
  /^[ \t]*┃[ \t]*$/m.test(pane) && !/Generating|Working|Thinking/i.test(pane);
const isAtPrompt = (prompt: string) => (pane: string) =>
  (pane.trimEnd().split("\n").pop() ?? "").trimEnd().endsWith(prompt);

async function startShellFx(opts: {
  cols: number;
  rows: number;
  shell: "zsh" | "bash";
  replyHandler: () => Response | Promise<Response>;
}) {
  const prompt = opts.shell === "bash" ? "B_SH> " : "Z_SH> ";
  const promptTag = prompt.trimEnd();
  const dirs = createEnvDir(prompt);
  const gateway = startDynamicFakeGateway(opts.replyHandler);
  const zshBin = existsSync("/bin/zsh") ? "/bin/zsh" : "/usr/bin/zsh";
  const cmd = opts.shell === "bash"
    ? `/bin/bash --rcfile ${shellQuote(join(dirs.home, ".bashrc"))} -i`
    : `${shellQuote(zshBin)} -f -i -o NO_BEEP -o MONITOR`;
  const session = await TmuxSession.create({
    cmd,
    cwd: dirs.workspace,
    width: opts.cols,
    height: opts.rows,
    env: {
      HOME: dirs.home,
      ZDOTDIR: dirs.home,
      PS1: prompt,
      PROMPT: prompt,
      RPROMPT: "",
      SHELL: opts.shell === "bash" ? "/bin/bash" : zshBin,
      AI_GATEWAY_API_KEY: "fake-suspend-resume-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_THEME: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_SOUND: "0",
      FX_NO_OPEN_BROWSER: "1",
      FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TRACE_LOG: dirs.trace,
      FX_E2E_DISABLE_DOTENV: "1",
      TMUX: undefined,
    },
  });
  sessions.add(session);
  await session.waitForPane(isAtPrompt(promptTag), TIMEOUT_MS);
  if (opts.shell === "bash") {
    await session.sendText("set -m");
    await session.waitForPane(isAtPrompt(promptTag), TIMEOUT_MS);
  }
  await session.sendText(`env -u TMUX ${shellQuote(FX_BIN)} 2>${shellQuote(dirs.stderr)}`);
  await session.waitForPane(isIdleComposer, TIMEOUT_MS);

  async function suspendAndResume(shellCmd: string, marker: string, resizeTo?: [number, number]) {
    const offset = traceLength(dirs.trace);
    await session.sendKeys("C-z");
    await session.waitForPane(isAtPrompt(promptTag), TIMEOUT_MS);
    await session.sendText(shellCmd);
    await session.waitForPane((p) => p.includes(marker) && isAtPrompt(promptTag)(p), TIMEOUT_MS);
    if (resizeTo) {
      await session.resizeWindow(resizeTo[0], resizeTo[1], 150);
    }
    await session.sendText("fg");
    await waitForTraceSince(dirs.trace, offset, "event=job_control_resume_redraw");
    await session.waitForPane((p) => /^[ \t]*┃/m.test(p), TIMEOUT_MS);
    await waitStablePane(session, 80, 1_500);
    return offset;
  }

  return { session, gateway, dirs, promptTag, suspendAndResume };
}

for (const [cols, rows] of [[80, 24], [110, 34], [45, 20]] as const) {
  tmuxTest(`typing after Ctrl+Z and fg keeps visible rows at ${cols}x${rows}`, async () => {
    const reply = Array.from({ length: 30 }, (_, i) => `LINE_${i + 1}`).join("\n");
    const ctx = await startShellFx({ cols, rows, shell: "zsh", replyHandler: () => fakeGatewayFinalText(reply) });
    try {
      await ctx.session.sendLiteral("hi");
      await ctx.session.sendKeys("Enter");
      await ctx.session.waitForPane((p) => p.includes("LINE_30") && isIdleComposer(p), TIMEOUT_MS);

      await ctx.suspendAndResume("echo HELLO_SHELL", "HELLO_SHELL");
      const paneBefore = await ctx.session.capturePane();
      const histBefore = historySize(ctx.session);
      const before = paneStats(paneBefore);
      expect(before.aboveComposer, `trace: ${ctx.dirs.trace}`).toBeGreaterThan(0);
      expect(paneBefore).toContain("HELLO_SHELL");

      await ctx.session.sendLiteral("x");
      await ctx.session.waitForPane((p) => /┃ x/.test(p), TIMEOUT_MS);
      const paneAfter = await waitStablePane(ctx.session, 80);
      const histAfter = historySize(ctx.session);
      const after = paneStats(paneAfter, /┃ x/);

      expect(after.aboveComposer, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBeGreaterThan(0);
      expect(paneAfter, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toContain("HELLO_SHELL");
      expect(histAfter, `trace: ${ctx.dirs.trace}`).toBe(histBefore);
      expect(readFileSync(ctx.dirs.stderr, "utf8")).toBe("");
    } finally {
      ctx.gateway.stop();
    }
  }, 45_000);
}

for (const shell of ["zsh", "bash"] as const) {
  tmuxTest(`typing after Ctrl+Z and fg keeps visible rows in ${shell}`, async () => {
    const reply = Array.from({ length: 30 }, (_, i) => `LINE_${i + 1}`).join("\n");
    const ctx = await startShellFx({ cols: 80, rows: 24, shell, replyHandler: () => fakeGatewayFinalText(reply) });
    try {
      await ctx.session.sendLiteral("hi");
      await ctx.session.sendKeys("Enter");
      await ctx.session.waitForPane((p) => p.includes("LINE_30") && isIdleComposer(p), TIMEOUT_MS);

      await ctx.suspendAndResume("echo HELLO_SHELL", "HELLO_SHELL");
      const histBefore = historySize(ctx.session);
      await ctx.session.sendLiteral("x");
      await ctx.session.waitForPane((p) => /┃ x/.test(p), TIMEOUT_MS);
      const paneAfter = await waitStablePane(ctx.session, 80);
      const after = paneStats(paneAfter, /┃ x/);

      expect(after.aboveComposer, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBeGreaterThan(0);
      expect(paneAfter, `trace: ${ctx.dirs.trace}`).toContain("HELLO_SHELL");
      expect(historySize(ctx.session), `trace: ${ctx.dirs.trace}`).toBe(histBefore);
    } finally {
      ctx.gateway.stop();
    }
  }, 45_000);
}

tmuxTest("twice in a row Ctrl+Z and fg keeps visible rows on each keystroke", async () => {
  const reply = Array.from({ length: 30 }, (_, i) => `LINE_${i + 1}`).join("\n");
  const ctx = await startShellFx({ cols: 80, rows: 24, shell: "zsh", replyHandler: () => fakeGatewayFinalText(reply) });
  try {
    await ctx.session.sendLiteral("hi");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("LINE_30") && isIdleComposer(p), TIMEOUT_MS);

    await ctx.suspendAndResume("echo ONE", "ONE");
    const h1 = historySize(ctx.session);
    await ctx.session.sendLiteral("a");
    await ctx.session.waitForPane((p) => /┃ a/.test(p), TIMEOUT_MS);
    const p1 = await waitStablePane(ctx.session, 80);
    expect(p1).toContain("ONE");
    expect(historySize(ctx.session)).toBe(h1);

    await ctx.suspendAndResume("echo TWO", "TWO");
    const h2 = historySize(ctx.session);
    await ctx.session.sendLiteral("b");
    await ctx.session.waitForPane((p) => /┃ ab/.test(p), TIMEOUT_MS);
    const p2 = await waitStablePane(ctx.session, 80);
    expect(paneStats(p2, /┃ ab/).aboveComposer).toBeGreaterThan(0);
    expect(p2).toContain("TWO");
    expect(historySize(ctx.session)).toBe(h2);
  } finally {
    ctx.gateway.stop();
  }
}, 45_000);

tmuxTest("clear during suspend keeps mid-screen layout on first keystroke after fg", async () => {
  const reply = Array.from({ length: 30 }, (_, i) => `LINE_${i + 1}`).join("\n");
  const ctx = await startShellFx({ cols: 80, rows: 24, shell: "zsh", replyHandler: () => fakeGatewayFinalText(reply) });
  try {
    await ctx.session.sendLiteral("hi");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("LINE_30") && isIdleComposer(p), TIMEOUT_MS);

    await ctx.suspendAndResume("clear && echo HELLO_SHELL", "HELLO_SHELL");
    const paneBefore = await ctx.session.capturePane();
    const before = paneStats(paneBefore);
    const histBefore = historySize(ctx.session);
    expect(before.composerRow).toBeLessThan(20);
    expect(paneBefore).toContain("HELLO_SHELL");

    await ctx.session.sendLiteral("x");
    await ctx.session.waitForPane((p) => /┃ x/.test(p), TIMEOUT_MS);
    const paneAfter = await waitStablePane(ctx.session, 80);
    const after = paneStats(paneAfter, /┃ x/);
    expect(after.composerRow, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBe(before.composerRow);
    expect(paneAfter).toContain("HELLO_SHELL");
    expect(historySize(ctx.session)).toBe(histBefore);
  } finally {
    ctx.gateway.stop();
  }
}, 45_000);

for (const target of [[110, 34], [45, 20]] as const) {
  tmuxTest(`resize while suspended to ${target[0]}x${target[1]} keeps visible rows on first keystroke`, async () => {
    const reply = Array.from({ length: 30 }, (_, i) => `LINE_${i + 1}`).join("\n");
    const ctx = await startShellFx({ cols: 80, rows: 24, shell: "zsh", replyHandler: () => fakeGatewayFinalText(reply) });
    try {
      await ctx.session.sendLiteral("hi");
      await ctx.session.sendKeys("Enter");
      await ctx.session.waitForPane((p) => p.includes("LINE_30") && isIdleComposer(p), TIMEOUT_MS);

      await ctx.suspendAndResume("echo HELLO_SHELL", "HELLO_SHELL", [target[0], target[1]]);
      const histBefore = historySize(ctx.session);
      await ctx.session.sendLiteral("x");
      await ctx.session.waitForPane((p) => /┃ x/.test(p), TIMEOUT_MS);
      const paneAfter = await waitStablePane(ctx.session, 80);
      const after = paneStats(paneAfter, /┃ x/);
      expect(after.aboveComposer, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBeGreaterThan(0);
      expect(paneAfter, `trace: ${ctx.dirs.trace}`).toContain("HELLO_SHELL");
      expect(historySize(ctx.session), `trace: ${ctx.dirs.trace}`).toBe(histBefore);
    } finally {
      ctx.gateway.stop();
    }
  }, 45_000);
}

tmuxTest("Ctrl+Z and fg during a held stream preserves shell marker and delivers every line once", async () => {
  let release!: () => void;
  const held = new Promise<void>((r) => { release = r; });
  const ev = (v: unknown) => `data: ${JSON.stringify(v)}\n\n`;
  const ctx = await startShellFx({
    cols: 80,
    rows: 24,
    shell: "zsh",
    replyHandler: () =>
      new Response(new ReadableStream({
        async start(controller) {
          const enc = new TextEncoder();
          for (let i = 1; i <= 20; i += 1) {
            controller.enqueue(enc.encode(ev({ type: "text-delta", id: "st", delta: `SLINE_${String(i).padStart(2, "0")}\n` })));
          }
          controller.enqueue(enc.encode(ev({ type: "text-delta", id: "st", delta: "PARTIAL_MID" })));
          await held;
          controller.enqueue(enc.encode(ev({ type: "text-delta", id: "st", delta: "_DONE\nSLINE_21\n" })));
          controller.enqueue(enc.encode(`${ev({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}data: [DONE]\n\n`));
          controller.close();
        },
      }), { headers: { "content-type": "text/event-stream; charset=utf-8" } }),
  });
  try {
    await ctx.session.sendLiteral("stream");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForText("PARTIAL_MID", TIMEOUT_MS);

    await ctx.suspendAndResume("echo STREAM_SHELL", "STREAM_SHELL");
    await ctx.session.waitForText("PARTIAL_MID", TIMEOUT_MS);
    const histBefore = historySize(ctx.session);
    const paneBefore = await ctx.session.capturePane();
    expect(paneBefore, `trace: ${ctx.dirs.trace}\n${paneBefore}`).toContain("STREAM_SHELL");

    await ctx.session.sendLiteral("x");
    await ctx.session.waitForPane((p) => /┃ x/.test(p), TIMEOUT_MS);
    const paneMid = await ctx.session.capturePane();
    expect(paneMid, `trace: ${ctx.dirs.trace}\n${paneMid}`).toContain("STREAM_SHELL");
    expect(historySize(ctx.session), `trace: ${ctx.dirs.trace}`).toBe(histBefore);

    release();
    await ctx.session.waitForPane((p) => p.includes("SLINE_21") && !/Generating|Working/.test(p), TIMEOUT_MS);
    const sb = await ctx.session.captureFullScrollback();
    for (let i = 1; i <= 21; i += 1) {
      const tag = `SLINE_${String(i).padStart(2, "0")}`;
      expect(sb.split(tag).length - 1, `count of ${tag}`).toBe(1);
    }
    expect(sb.split("PARTIAL_MID_DONE").length - 1).toBe(1);
  } finally {
    release();
    ctx.gateway.stop();
  }
}, 45_000);

tmuxTest("short 10-line reply submit after fg does not scroll pre-suspend rows into a blank gap", async () => {
  let turn = 0;
  const ctx = await startShellFx({
    cols: 100,
    rows: 28,
    shell: "zsh",
    replyHandler: () => {
      turn += 1;
      if (turn === 1) return fakeGatewayFinalText(Array.from({ length: 10 }, (_, i) => `L_${String(i + 1).padStart(2, "0")}`).join("\n"));
      return fakeGatewayFinalText("SHORT_REPLY_TWO");
    },
  });
  try {
    await ctx.session.sendLiteral("first");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("L_10") && isIdleComposer(p), TIMEOUT_MS);

    await ctx.suspendAndResume("echo IMP_1 && echo IMP_2 && echo IMP_3", "IMP_3");
    const paneBefore = await ctx.session.capturePane();
    expect(paneBefore).toContain("IMP_3");

    await ctx.session.sendLiteral("hi");
    await ctx.session.waitForPane((p) => /┃ hi/.test(p), TIMEOUT_MS);
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("SHORT_REPLY_TWO") && isIdleComposer(p), TIMEOUT_MS);
    const paneAfter = await waitStablePane(ctx.session, 80);
    const after = paneStats(paneAfter);

    expect(paneAfter, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toContain("IMP_3");
    expect(after.composerRow, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBeGreaterThanOrEqual(24);
  } finally {
    ctx.gateway.stop();
  }
}, 45_000);

tmuxTest("opening and closing /model picker after fg leaves composer cleanly at bottom", async () => {
  const reply = Array.from({ length: 30 }, (_, i) => `LINE_${i + 1}`).join("\n");
  const ctx = await startShellFx({ cols: 80, rows: 24, shell: "zsh", replyHandler: () => fakeGatewayFinalText(reply) });
  try {
    await ctx.session.sendLiteral("hi");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("LINE_30") && isIdleComposer(p), TIMEOUT_MS);

    await ctx.suspendAndResume("echo HELLO_SHELL", "HELLO_SHELL");
    await ctx.session.sendText("/model");
    await ctx.session.waitForPane((p) => p.includes("Models") && p.includes("esc close"), TIMEOUT_MS);
    await ctx.session.sendKeys("Escape");
    await ctx.session.waitForPane((p) => !p.includes("esc close") && isIdleComposer(p), TIMEOUT_MS);
    const paneAfter = await waitStablePane(ctx.session, 80);
    const after = paneStats(paneAfter);

    expect(after.composerRow, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBeGreaterThanOrEqual(21);
    expect(after.aboveComposer, `trace: ${ctx.dirs.trace}\n${paneAfter}`).toBeGreaterThan(0);
  } finally {
    ctx.gateway.stop();
  }
}, 45_000);

tmuxTest("Ctrl+Z and fg past 65535 visual rows keeps visible rows and expands follow-up submit", async () => {
  const n = 66_000;
  const body = ["```text", ...Array.from({ length: n }, (_, i) => (i + 1 === n ? "END_66K" : (i + 1).toString(36))), "```"].join("\n");
  let turn = 0;
  const ctx = await startShellFx({
    cols: 80,
    rows: 24,
    shell: "zsh",
    replyHandler: () => {
      turn += 1;
      if (turn === 1) return fakeGatewayFinalText(body);
      return fakeGatewayFinalText(Array.from({ length: 10 }, (_, i) => `POST66K_${i + 1}`).join("\n"));
    },
  });
  try {
    await ctx.session.sendLiteral("go");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("END_66K") && isIdleComposer(p), 30_000);
    // Wait until background history catch-up finishes draining (scrollback and trace quiet).
    const drainDeadline = Date.now() + 30_000;
    let lastHist = historySize(ctx.session);
    let lastTrace = traceLength(ctx.dirs.trace);
    let quietSince = Date.now();
    while (Date.now() < drainDeadline) {
      await Bun.sleep(40);
      const curHist = historySize(ctx.session);
      const curTrace = traceLength(ctx.dirs.trace);
      if (curHist !== lastHist || curTrace !== lastTrace) {
        lastHist = curHist;
        lastTrace = curTrace;
        quietSince = Date.now();
      } else if (curHist >= 100 && Date.now() - quietSince >= 250) {
        break;
      }
    }

    await ctx.suspendAndResume("echo HELLO_66K", "HELLO_66K");
    const histBefore = historySize(ctx.session);
    await ctx.session.sendLiteral("x");
    await ctx.session.waitForPane((p) => /┃ x/.test(p), TIMEOUT_MS);
    const paneX = await waitStablePane(ctx.session, 80);
    expect(paneX, `trace: ${ctx.dirs.trace}\n${paneX}`).toContain("HELLO_66K");
    expect(historySize(ctx.session), `trace: ${ctx.dirs.trace}`).toBe(histBefore);

    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("POST66K_10") && isIdleComposer(p), TIMEOUT_MS);
    const paneSub = await waitStablePane(ctx.session, 80);
    const subStats = paneStats(paneSub);
    for (let i = 1; i <= 10; i += 1) {
      expect(paneSub, `trace: ${ctx.dirs.trace}\n${paneSub}`).toContain(`POST66K_${i}`);
    }
    expect(subStats.composerRow, `trace: ${ctx.dirs.trace}\n${paneSub}`).toBeGreaterThanOrEqual(22);
  } finally {
    ctx.gateway.stop();
  }
}, 60_000);

tmuxTest("vertical and width resizes after Ctrl+Z, fg, and short follow-up keep fx alive", async () => {
  let turn = 0;
  const ctx = await startShellFx({
    cols: 80,
    rows: 24,
    shell: "zsh",
    replyHandler: () => {
      turn += 1;
      if (turn === 1) return fakeGatewayFinalText(Array.from({ length: 30 }, (_, i) => `VR_${i + 1}`).join("\n"));
      return fakeGatewayFinalText("SHORT_ONE_LINE");
    },
  });
  try {
    await ctx.session.sendLiteral("hi");
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("VR_30") && isIdleComposer(p), TIMEOUT_MS);

    await ctx.suspendAndResume("echo B_MK", "B_MK");
    await ctx.session.sendLiteral("FOLLOWUP_99");
    await ctx.session.waitForPane((p) => p.includes("FOLLOWUP_99"), TIMEOUT_MS);
    await ctx.session.sendKeys("Enter");
    await ctx.session.waitForPane((p) => p.includes("SHORT_ONE_LINE") && isIdleComposer(p), TIMEOUT_MS);

    for (const [cols, rows] of [[80, 25], [80, 30], [80, 20], [60, 24], [90, 25]] as const) {
      await ctx.session.resizeWindow(cols, rows, 200);
      const pane = await waitStablePane(ctx.session, 80, 2_000);
      const stderr = readFileSync(ctx.dirs.stderr, "utf8");
      expect(stderr, `after resize to ${cols}x${rows}, trace=${ctx.dirs.trace}`).toBe("");
      expect(isAtPrompt(ctx.promptTag)(pane), `exited to shell after ${cols}x${rows}:\n${pane}`).toBe(false);
    }

    await ctx.session.sendLiteral("alive");
    await ctx.session.waitForPane((p) => /┃ alive/.test(p), TIMEOUT_MS);
    expect(readFileSync(ctx.dirs.stderr, "utf8")).toBe("");
  } finally {
    ctx.gateway.stop();
  }
}, 45_000);

tmuxTest("fixed-seed outside fuzz across sizes, shells, clear, resize, and submit preserves visible rows", async () => {
  const runSeed = async (seed: number) => {
    let state = (seed * 0x9e3779b1) >>> 0;
    const next = (limit: number) => {
      state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0;
      return Math.floor((state / 2 ** 32) * limit);
    };
    const cols = 45 + next(80);
    const rows = 14 + next(24);
    const shell = next(2) === 0 ? "zsh" : "bash";
    const replyLines = 5 + next(45);
    const cycles = 1 + next(2);
    const steps: string[] = [`seed=${seed} ${cols}x${rows} ${shell} lines=${replyLines} cycles=${cycles}`];

    let turn = 0;
    const ctx = await startShellFx({
      cols,
      rows,
      shell,
      replyHandler: () => {
        turn += 1;
        if (turn === 1) return fakeGatewayFinalText(Array.from({ length: replyLines }, (_, i) => `F_${i + 1}`).join("\n"));
        return fakeGatewayFinalText(`FOLLOW_${turn}`);
      },
    });
    try {
      await ctx.session.sendLiteral("go");
      await ctx.session.sendKeys("Enter");
      await ctx.session.waitForPane((p) => p.includes(`F_${replyLines}`) && isIdleComposer(p), TIMEOUT_MS);

      for (let c = 1; c <= cycles; c += 1) {
        const doClear = next(4) === 0;
        const doResize = next(3) === 0;
        const marker = `MK_${seed}_${c}`;
        const cmd = doClear ? `clear && echo ${marker}` : `echo ${marker}`;
        const resizeTo: [number, number] | undefined = doResize ? [45 + next(80), 14 + next(24)] : undefined;
        steps.push(`c${c}: ${cmd}${resizeTo ? ` resize=${resizeTo.join("x")}` : ""}`);

        await ctx.suspendAndResume(cmd, marker, resizeTo);
        const before = await ctx.session.capturePane();
        const histBefore = historySize(ctx.session);
        const beforeStats = paneStats(before);

        const ch = String.fromCharCode(97 + ((seed + c) % 26));
        steps.push(`type=${ch}`);
        await ctx.session.sendLiteral(ch);
        await ctx.session.waitForPane((p) => new RegExp(`┃ .*${ch}`).test(p), TIMEOUT_MS);
        const after = await waitStablePane(ctx.session, 60);
        const afterStats = paneStats(after, new RegExp(`┃ .*${ch}`));
        const histAfter = historySize(ctx.session);
        const ctxMsg = `${steps.join(" | ")} trace=${ctx.dirs.trace}\n${after}`;

        if (before.includes(marker)) {
          expect(after, ctxMsg).toContain(marker);
        }
        if (beforeStats.aboveComposer > 0) {
          expect(afterStats.aboveComposer, ctxMsg).toBeGreaterThan(0);
        }
        expect(histAfter, ctxMsg).toBe(histBefore);

        if (c === cycles && next(3) === 0 && !doClear && replyLines <= 12) {
          const expectedFollow = `FOLLOW_${turn + 1}`;
          steps.push("submit");
          await ctx.session.sendKeys("Enter");
          await ctx.session.waitForPane((p) => p.includes(expectedFollow) && isIdleComposer(p), TIMEOUT_MS);
          const sub = await waitStablePane(ctx.session, 60);
          const subStats = paneStats(sub);
          expect(subStats.aboveComposer, `${ctxMsg}\n${sub}`).toBeGreaterThan(0);
        }
      }
      expect(readFileSync(ctx.dirs.stderr, "utf8"), steps.join(" | ")).toBe("");
    } finally {
      sessions.delete(ctx.session);
      await ctx.session.kill().catch(() => {});
      ctx.gateway.stop();
    }
  };

  for (let start = 1; start <= 20; start += 4) {
    await Promise.all([0, 1, 2, 3].map((off) => runSeed(start + off)));
  }
}, 240_000);
