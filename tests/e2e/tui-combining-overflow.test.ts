import { afterAll, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  FX_BIN,
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  runFx,
} from "../evals/eval-helpers";
import { PtySession } from "./pty-session";
import {
  FAKE_GATEWAY_MODEL,
  TITLE_GENERATION_MARKER,
  TmuxSession,
  fakeGatewayFinalText,
  killLiveTmuxSessions,
  shellQuote,
  startDynamicFakeGateway,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 15_000;
const hasTmux = tmuxAvailable();
const TRACE_SCOPES = "frame_commit,frame_schedule,render,resize,core";

afterAll(async () => {
  await killLiveTmuxSessions();
});

async function waitForCondition(
  fn: () => boolean | Promise<boolean>,
  label: string,
  timeoutMs = TIMEOUT,
  abort?: () => string | null,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await fn()) return;
    const reason = abort?.();
    if (reason !== null && reason !== undefined) {
      throw new Error(`Aborted waiting for ${label}: ${reason}`);
    }
    await Bun.sleep(20);
  }
  throw new Error(`Timed out waiting for ${label} after ${timeoutMs}ms`);
}

function readCrashReport(home: string): string {
  const crashPath = join(home, ".fx", "diagnostics", "last-crash.jsonl");
  if (!existsSync(crashPath)) return "";
  const lines = readFileSync(crashPath, "utf8").split("\n");
  const fatal = lines.find((line) => line.includes('"fatal_error"'));
  return (fatal ?? lines[0] ?? "").trim();
}

function readFileOrEmpty(path: string): string {
  return existsSync(path) ? readFileSync(path, "utf8") : "";
}

function countOccurrences(haystack: string, needle: string): number {
  if (needle.length === 0) return 0;
  let count = 0;
  let pos = 0;
  for (;;) {
    const idx = haystack.indexOf(needle, pos);
    if (idx < 0) return count;
    count += 1;
    pos = idx + needle.length;
  }
}

function initProfile(home: string): {
  workspace: string;
  tmpDir: string;
  tracePath: string;
  stderrPath: string;
} {
  const workspace = join(home, "ws");
  const tmpDir = join(home, "tmp");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(tmpDir, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ permission_mode: "auto", yolo_acknowledged: true }),
  );
  return {
    workspace,
    tmpDir,
    tracePath: join(home, "trace.log"),
    stderrPath: join(home, "stderr.log"),
  };
}

function makeTmuxEnv(
  home: string,
  gateway: { baseUrl: string; chatUrl: string },
  tracePath: string,
): Record<string, string | undefined> {
  return {
    HOME: home,
    FX_HOME: join(home, ".fx"),
    AI_GATEWAY_API_KEY: "fake-combining-overflow-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_NO_OPEN_BROWSER: "1",
    FX_SOUND: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_PERMISSION_MODE: "auto",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: TRACE_SCOPES,
  };
}

function makePtyEnv(
  home: string,
  tmpDir: string,
  gateway: { baseUrl: string; chatUrl: string },
  tracePath: string,
): Record<string, string> {
  return {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: home,
    FX_HOME: join(home, ".fx"),
    TMPDIR: tmpDir,
    TERM: "xterm-256color",
    AI_GATEWAY_API_KEY: "fake-combining-overflow-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_OAUTH_ISSUER_URL: gateway.baseUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_NO_OPEN_BROWSER: "1",
    FX_SOUND: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_PERMISSION_MODE: "auto",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: TRACE_SCOPES,
  };
}

function paneStatus(session: TmuxSession): { dead: boolean; code: string } {
  const st = session.paneStatus();
  return { dead: st.dead, code: st.status === null ? "" : String(st.status) };
}

async function waitForExitStatus(session: TmuxSession, label: string): Promise<number | null> {
  let last = session.paneStatus();
  await waitForCondition(() => {
    last = session.paneStatus();
    return last.dead;
  }, label, TIMEOUT);
  if (last.status === null) {
    // On Linux tmux, pane_dead can flip on PTY EOF briefly before SIGCHLD populates pane_dead_status.
    await waitForCondition(() => {
      last = session.paneStatus();
      return last.status !== null;
    }, `${label} status`, 2_000).catch(() => {});
  }
  return last.status;
}

function makeFiller(lines: number): string {
  if (lines <= 0) return "";
  return (
    Array.from(
      { length: lines },
      (_, i) => `row_${String(i).padStart(2, "0")}_${((i * 7919) % 0xfffff).toString(16).padStart(5, "0")}`,
    ).join("\n") + "\n"
  );
}

function formatCluster(
  base: string,
  mark: string,
  count: number,
  context: "plain" | "code" | "table",
): string {
  const cluster = `${base}${mark.repeat(count)}`;
  if (context === "code") {
    return `\`\`\`text\n${cluster}\n\`\`\``;
  }
  if (context === "table") {
    return `| col | value |\n| --- | --- |\n| k | ${cluster} |`;
  }
  return cluster;
}

interface ProbeCounters {
  da1: number;
  osc11: number;
  cpr: number;
  decCpr: number;
}

function answerPtyProbes(pty: PtySession, counters: ProbeCounters): void {
  const out = pty.output();
  // Reply to cursor-position probes before DA1 so the DA1 fence never races ahead of CPR.
  const cpr = countOccurrences(out, "\x1b[6n");
  while (counters.cpr < cpr) {
    counters.cpr += 1;
    pty.write("\x1b[1;1R");
  }
  const decCpr = countOccurrences(out, "\x1b[?6n");
  while (counters.decCpr < decCpr) {
    counters.decCpr += 1;
    pty.write("\x1b[?1;1R");
  }
  const osc11 = countOccurrences(out, "\x1b]11;?");
  while (counters.osc11 < osc11) {
    counters.osc11 += 1;
    pty.write("\x1b]11;rgb:0000/0000/0000\x1b\\");
  }
  const da1 = countOccurrences(out, "\x1b[c");
  while (counters.da1 < da1) {
    counters.da1 += 1;
    pty.write("\x1b[?62;22c");
  }
}

async function waitForResizeSettled(
  tracePath: string,
  cols: number,
  rows: number,
  label: string,
  abort: () => string | null,
  priorCommits: number,
  onPoll?: () => void,
): Promise<void> {
  const sizeToken = `new=${cols}x${rows}`;
  await waitForCondition(
    () => {
      onPoll?.();
      const trace = readFileOrEmpty(tracePath);
      const sizeIdx = trace.lastIndexOf(sizeToken);
      if (sizeIdx < 0) return false;
      const tail = trace.slice(sizeIdx);
      const settled = tail.includes("settled=true") || tail.includes("settled_reset_committed");
      const commits = countOccurrences(trace, "[frame_commit]");
      return settled && commits > priorCommits;
    },
    `${label}: resize ${cols}x${rows} settled`,
    TIMEOUT,
    abort,
  );
}

interface PtyScrollCase {
  label: string;
  reply: string;
  sentinel: string;
  cols?: number;
  rows?: number;
  resizeTo?: readonly [number, number];
  home?: string;
}

async function runPtyScrollCase(opts: PtyScrollCase): Promise<{
  exitCode: number | null;
  signal: string | null;
  stderr: string;
  crash: string;
  tracePath: string;
}> {
  const ownHome = opts.home === undefined;
  const home = opts.home ?? createIsolatedTestHome();
  const { workspace, tmpDir, tracePath } = initProfile(home);
  const ptyDir = join(home, "pty");
  mkdirSync(ptyDir, { recursive: true });
  const gateway = startDynamicFakeGateway((body) => {
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Title");
    return fakeGatewayFinalText(opts.reply);
  });

  let pty: PtySession | undefined;
  try {
    pty = await PtySession.launch({
      bin: FX_BIN,
      args: ["RENDER_OVERFLOW_CASE"],
      cwd: workspace,
      dir: ptyDir,
      env: makePtyEnv(home, tmpDir, gateway, tracePath),
      cols: opts.cols ?? 80,
      rows: opts.rows ?? 24,
    });
    const counters: ProbeCounters = { da1: 0, osc11: 0, cpr: 0, decCpr: 0 };
    const abort = () => {
      const ex = pty!.exited();
      if (!ex) return null;
      const err = pty!.stderr().trim();
      const crash = readCrashReport(home);
      return `exited code=${ex.code} signal=${ex.signal} stderr=${JSON.stringify(err)} crash=${crash} trace=${tracePath}`;
    };

    await waitForCondition(
      () => {
        answerPtyProbes(pty!, counters);
        return pty!.output().includes(opts.sentinel);
      },
      `${opts.label}: sentinel rendered`,
      TIMEOUT,
      abort,
    );
    await waitForCondition(
      () => {
        answerPtyProbes(pty!, counters);
        const trace = readFileOrEmpty(tracePath);
        return trace.includes("event=prompt_finish") || trace.includes("turn_end") || trace.includes("[frame_commit]");
      },
      `${opts.label}: frame committed`,
      TIMEOUT,
      abort,
    );

    if (
      opts.resizeTo !== undefined &&
      (opts.resizeTo[0] !== (opts.cols ?? 80) || opts.resizeTo[1] !== (opts.rows ?? 24))
    ) {
      const priorCommits = countOccurrences(readFileOrEmpty(tracePath), "[frame_commit]");
      pty.resize(opts.resizeTo[0], opts.resizeTo[1]);
      // The PTY is not the controlling terminal, so also send SIGWINCH.
      process.kill(pty.pid, "SIGWINCH");
      await waitForResizeSettled(
        tracePath,
        opts.resizeTo[0],
        opts.resizeTo[1],
        opts.label,
        abort,
        priorCommits,
        () => answerPtyProbes(pty!, counters),
      );
    }

    // Request a clean exit once output has settled.
    await pty.waitForQuietOutput(120, 3_000);
    pty.write("\x04");
    let exit = await pty.waitForExit(1_500);
    if (!exit) {
      pty.write("\x03");
      await waitForCondition(() => pty!.exited() !== null || pty!.output().includes("again"), `${opts.label}: ctrl-c prompt`, 1_000).catch(() => {});
      pty.write("\x03");
      exit = await pty.waitForExit(TIMEOUT);
    }
    return {
      exitCode: exit?.code ?? null,
      signal: exit?.signal ?? null,
      stderr: pty.stderr().trim(),
      crash: readCrashReport(home),
      tracePath,
    };
  } finally {
    if (pty) await pty.dispose();
    gateway.stop();
    if (ownHome) cleanupIsolatedTestHome(home);
  }
}

async function runTmuxScrollCase(opts: {
  label: string;
  reply: string;
  sentinel: string;
  cols: number;
  rows: number;
  resizeTo?: readonly [number, number];
  home?: string;
}): Promise<{
  stderr: string;
  crash: string;
  tracePath: string;
}> {
  const ownHome = opts.home === undefined;
  const home = opts.home ?? createIsolatedTestHome();
  const { workspace, tracePath, stderrPath } = initProfile(home);
  writeFileSync(stderrPath, "");
  const gateway = startDynamicFakeGateway((body) => {
    if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Title");
    return fakeGatewayFinalText(opts.reply);
  });

  let session: TmuxSession | undefined;
  try {
    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} ${shellQuote("RENDER_OVERFLOW_CASE")}`,
      cwd: workspace,
      env: makeTmuxEnv(home, gateway, tracePath),
      width: opts.cols,
      height: opts.rows,
      stderrPath,
      isolated: true,
      remainOnExit: true,
    });
    session.run(["set-option", "-w", "-t", session.name, "window-size", "manual"], { stdio: "pipe" });
    const abort = () => {
      const st = paneStatus(session!);
      if (!st.dead) return null;
      return `pane died code=${st.code} stderr=${JSON.stringify(readFileOrEmpty(stderrPath).trim())} crash=${readCrashReport(home)} trace=${tracePath}`;
    };

    await waitForCondition(
      async () => (await session!.capturePane()).includes(opts.sentinel),
      `${opts.label}: sentinel rendered`,
      TIMEOUT,
      abort,
    );
    await session.waitForReplyAndTurnEnd(opts.sentinel, TIMEOUT);

    if (opts.resizeTo !== undefined && (opts.resizeTo[0] !== opts.cols || opts.resizeTo[1] !== opts.rows)) {
      const priorCommits = countOccurrences(readFileOrEmpty(tracePath), "[frame_commit]");
      await session.resizeWindow(opts.resizeTo[0], opts.resizeTo[1], 0);
      await waitForResizeSettled(tracePath, opts.resizeTo[0], opts.resizeTo[1], opts.label, abort, priorCommits);
    }

    expect(paneStatus(session).dead, `${opts.label}: alive before exit (trace: ${tracePath})`).toBe(false);
    await session.sendKeys("C-d");
    const exitCode = await waitForExitStatus(session, `${opts.label}: clean exit`);
    expect(exitCode, `${opts.label}: exit code (stderr: ${readFileOrEmpty(stderrPath)}, trace: ${tracePath})`).toBe(0);

    return {
      stderr: readFileOrEmpty(stderrPath).trim(),
      crash: readCrashReport(home),
      tracePath,
    };
  } finally {
    if (session) await session.kill();
    gateway.stop();
    if (ownHome) cleanupIsolatedTestHome(home);
  }
}

async function runPool<T>(
  items: readonly T[],
  concurrency: number,
  worker: (item: T) => Promise<void>,
): Promise<void> {
  let next = 0;
  const runners = Array.from({ length: Math.min(concurrency, items.length) }, async () => {
    while (next < items.length) {
      const idx = next++;
      await worker(items[idx]!);
    }
  });
  await Promise.all(runners);
}

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("shadow VT over_limit survives provisional launch", () => {
  test("Path A: scrolling past 64-byte combining and zero-width clusters stays alive in PTY", async () => {
    const filler = makeFiller(35);
    const cases: Array<{ label: string; body: string }> = [
      { label: "u0301-32-boundary", body: formatCluster("e", "\u0301", 32, "plain") },
      { label: "u0301-33-over", body: formatCluster("e", "\u0301", 33, "plain") },
      { label: "u200b-22-zwsp", body: formatCluster("a", "\u200b", 22, "plain") },
      { label: "u200d-22-zwj", body: formatCluster("a", "\u200d", 22, "plain") },
      { label: "ufe0f-22-vs16", body: formatCluster("a", "\ufe0f", 22, "plain") },
      { label: "u0e47-22-thai", body: formatCluster("\u0e01", "\u0e47", 22, "plain") },
      { label: "u0301-33-code", body: formatCluster("e", "\u0301", 33, "code") },
      { label: "u0301-33-table", body: formatCluster("e", "\u0301", 33, "table") },
    ];
    await runPool(cases, 4, async (c) => {
      const sentinel = `DONE_${c.label}`;
      const res = await runPtyScrollCase({
        label: c.label,
        reply: `${filler}${c.body}\n${sentinel}\n`,
        sentinel,
      });
      expect(res.exitCode, `${c.label} exit (stderr=${res.stderr}, crash=${res.crash}, trace=${res.tracePath})`).toBe(0);
      expect(res.signal, `${c.label} signal`).toBeNull();
      expect(res.stderr, `${c.label} stderr`).toBe("");
      expect(res.crash, `${c.label} crash report`).toBe("");
    });
  }, 60_000);

  test.skipIf(!hasTmux)("Path B: tmux resume of 100-mark reply survives resize 80x24 -> 50x16 and accepts typing", async () => {
    const home = createIsolatedTestHome();
    const { workspace, tracePath, stderrPath } = initProfile(home);
    writeFileSync(stderrPath, "");
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Title");
      return fakeGatewayFinalText(`e${"\u0301".repeat(100)}\nDONE_RESUME\n`);
    });
    let session: TmuxSession | undefined;
    try {
      const ask = await runFx(["ask", "SAVE_COMB100"], {
        cwd: workspace,
        env: makeTmuxEnv(home, gateway, join(home, "ask-trace.log")),
        timeoutMs: TIMEOUT,
      });
      expect(ask.code, `fx ask stderr: ${ask.stderr}`).toBe(0);

      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: workspace,
        env: makeTmuxEnv(home, gateway, tracePath),
        width: 80,
        height: 24,
        stderrPath,
        isolated: true,
        remainOnExit: true,
      });
      session.run(["set-option", "-w", "-t", session.name, "window-size", "manual"], { stdio: "pipe" });
      const abort = () => {
        const st = paneStatus(session!);
        if (!st.dead) return null;
        return `pane died code=${st.code} stderr=${JSON.stringify(readFileOrEmpty(stderrPath).trim())} crash=${readCrashReport(home)} trace=${tracePath}`;
      };
      await waitForCondition(
        async () => (await session!.capturePane()).includes("DONE_RESUME"),
        "path-b-resume: initial frame",
        TIMEOUT,
        abort,
      );
      await session.waitForComposer(TIMEOUT);

      const priorCommits = countOccurrences(readFileOrEmpty(tracePath), "[frame_commit]");
      await session.resizeWindow(50, 16, 0);
      await waitForResizeSettled(tracePath, 50, 16, "path-b-resume", abort, priorCommits);

      expect(
        paneStatus(session).dead,
        `path-b died after resize (stderr=${readFileOrEmpty(stderrPath).trim()}, crash=${readCrashReport(home)}, trace=${tracePath})`,
      ).toBe(false);
      await session.waitForComposer(TIMEOUT);
      await session.sendLiteralText("ALIVE_OK");
      await session.waitForText("ALIVE_OK", TIMEOUT);
      expect(readFileOrEmpty(stderrPath).trim(), `path-b stderr`).toBe("");
      expect(readCrashReport(home), `path-b crash`).toBe("");

      await session.sendKeys("C-u");
      await session.sendKeys("C-d");
      const exitCode = await waitForExitStatus(session, "path-b clean exit");
      expect(exitCode, `path-b exit code`).toBe(0);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 45_000);

  test.skipIf(!hasTmux)("Path C: fx -c after scrolling over-limit reply survives resize 80x24 -> 50x16", async () => {
    const home = createIsolatedTestHome();
    let session: TmuxSession | undefined;
    let gateway: ReturnType<typeof startDynamicFakeGateway> | undefined;
    try {
      const first = await runTmuxScrollCase({
        label: "path-c-initial",
        reply: `${makeFiller(35)}e${"\u0301".repeat(33)}\nDONE_CONT\n`,
        sentinel: "DONE_CONT",
        cols: 80,
        rows: 24,
        home,
      });
      expect(first.stderr).toBe("");
      expect(first.crash).toBe("");

      const workspace = join(home, "ws");
      const tracePath = join(home, "continue-trace.log");
      const stderrPath = join(home, "continue-stderr.log");
      writeFileSync(stderrPath, "");
      gateway = startDynamicFakeGateway((body) => {
        if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayFinalText("Title");
        return fakeGatewayFinalText("FOLLOWUP_OK\n");
      });
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} -c`,
        cwd: workspace,
        env: makeTmuxEnv(home, gateway, tracePath),
        width: 80,
        height: 24,
        stderrPath,
        isolated: true,
        remainOnExit: true,
      });
      session.run(["set-option", "-w", "-t", session.name, "window-size", "manual"], { stdio: "pipe" });
      await session.waitForComposer(TIMEOUT);

      const abort = () => {
        const st = paneStatus(session!);
        if (!st.dead) return null;
        return `pane died code=${st.code} stderr=${JSON.stringify(readFileOrEmpty(stderrPath).trim())} crash=${readCrashReport(home)} trace=${tracePath}`;
      };
      const priorCommits = countOccurrences(readFileOrEmpty(tracePath), "[frame_commit]");
      await session.resizeWindow(50, 16, 0);
      await waitForResizeSettled(tracePath, 50, 16, "path-c-continue", abort, priorCommits);

      expect(
        paneStatus(session).dead,
        `path-c died after resize (stderr=${readFileOrEmpty(stderrPath).trim()}, crash=${readCrashReport(home)}, trace=${tracePath})`,
      ).toBe(false);
      expect(readFileOrEmpty(stderrPath).trim(), `path-c stderr`).toBe("");
      expect(readCrashReport(home), `path-c crash`).toBe("");

      await session.sendKeys("C-d");
      const exitCode = await waitForExitStatus(session, "path-c clean exit");
      expect(exitCode, `path-c exit code`).toBe(0);
    } finally {
      if (session) await session.kill();
      gateway?.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 45_000);

  test("outside seeded fuzz: 24 random combining/context/resize/transport sequences stay alive", async () => {
    const marks: Array<{ name: string; base: string; mark: string }> = [
      { name: "u0301", base: "e", mark: "\u0301" },
      { name: "u200b", base: "a", mark: "\u200b" },
      { name: "u200d", base: "a", mark: "\u200d" },
      { name: "ufe0f", base: "a", mark: "\ufe0f" },
      { name: "u0e47", base: "\u0e01", mark: "\u0e47" },
    ];
    const contexts = ["plain", "code", "table"] as const;
    const seeds = Array.from({ length: 24 }, (_, i) => i + 1);

    await runPool(seeds, 4, async (seed) => {
      const rng = mulberry32(0x434f_4d42 + seed * 977);
      const spec = marks[Math.floor(rng() * marks.length)]!;
      const count = 30 + Math.floor(rng() * 91);
      const context = contexts[Math.floor(rng() * contexts.length)]!;
      const fillerLines = Math.floor(rng() * 41);
      const cols = 40 + Math.floor(rng() * 81);
      const rows = 12 + Math.floor(rng() * 23);
      const doResize = rng() < 0.7;
      const nextCols = 40 + Math.floor(rng() * 81);
      const nextRows = 12 + Math.floor(rng() * 23);
      const useTmux = hasTmux && rng() < 0.5;
      const resizeTo: readonly [number, number] | undefined =
        doResize && (nextCols !== cols || nextRows !== rows) ? [nextCols, nextRows] : undefined;
      const desc = `seed=${seed} transport=${useTmux ? "tmux" : "pty"} mark=${spec.name}x${count} ctx=${context} filler=${fillerLines} size=${cols}x${rows}${resizeTo ? `->${resizeTo[0]}x${resizeTo[1]}` : ""}`;
      const sentinel = `FUZZ_DONE_${seed}`;
      const reply = `${makeFiller(fillerLines)}${formatCluster(spec.base, spec.mark, count, context)}\n${sentinel}\n`;

      try {
        if (useTmux) {
          const res = await runTmuxScrollCase({
            label: desc,
            reply,
            sentinel,
            cols,
            rows,
            resizeTo,
          });
          expect(res.stderr, `${desc} stderr (trace: ${res.tracePath})`).toBe("");
          expect(res.crash, `${desc} crash (trace: ${res.tracePath})`).toBe("");
        } else {
          const res = await runPtyScrollCase({
            label: desc,
            reply,
            sentinel,
            cols,
            rows,
            resizeTo,
          });
          expect(res.exitCode, `${desc} exit (stderr=${res.stderr}, crash=${res.crash}, trace=${res.tracePath})`).toBe(0);
          expect(res.signal, `${desc} signal`).toBeNull();
          expect(res.stderr, `${desc} stderr`).toBe("");
          expect(res.crash, `${desc} crash`).toBe("");
        }
      } catch (err) {
        throw new Error(`${desc}: ${err instanceof Error ? err.message : String(err)}`);
      }
    });
  }, 120_000);
});
