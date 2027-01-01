import { afterAll, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  FX_BIN,
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
} from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  fakeGatewayFinalText,
  heldFakeGatewayFinalText,
  killLiveTmuxSessions,
  shellQuote,
  startDynamicFakeGateway,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 15_000;
const hasTmux = tmuxAvailable();

afterAll(async () => {
  await killLiveTmuxSessions();
});

async function waitForCondition(
  fn: () => boolean | Promise<boolean>,
  label: string,
  timeoutMs = TIMEOUT,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await fn()) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${label} after ${timeoutMs}ms`);
}

function makeEnv(
  home: string,
  gateway: { baseUrl: string; chatUrl: string },
  tracePath: string,
): Record<string, string | undefined> {
  return {
    HOME: home,
    FX_HOME: join(home, ".fx"),
    AI_GATEWAY_API_KEY: "fake-ctrlo-exit-resize-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_NO_OPEN_BROWSER: "1",
    FX_SOUND: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    NO_COLOR: "1",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "scroll,shutdown,full_transcript,full_transcript_cache,resize",
  };
}

function initProfile(home: string): { workspace: string; tracePath: string; rawPath: string; pidPath: string; exitPath: string } {
  const workspace = join(home, "ws");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ permission_mode: "auto", yolo_acknowledged: true }),
  );
  return {
    workspace,
    tracePath: join(home, "trace.log"),
    rawPath: join(home, "raw.out"),
    pidPath: join(home, "fx.pid"),
    exitPath: join(home, "exit.code"),
  };
}

function alternateOn(session: TmuxSession): string {
  return session.run(["display-message", "-p", "-t", session.name, "#{alternate_on}"], {
    encoding: "utf8",
    stdio: "pipe",
  }).trim();
}

function captureJoinedScrollback(session: TmuxSession): string {
  return session.run(["capture-pane", "-p", "-J", "-S", "-", "-E", "-", "-t", session.name], {
    encoding: "utf8",
    stdio: "pipe",
    maxBuffer: 16 * 1024 * 1024,
  });
}

function captureJoinedPane(session: TmuxSession): string {
  return session.run(["capture-pane", "-p", "-J", "-t", session.name], {
    encoding: "utf8",
    stdio: "pipe",
    maxBuffer: 16 * 1024 * 1024,
  });
}

function stopPaneOutputCapture(session: TmuxSession): void {
  session.run(["pipe-pane", "-t", session.name], { stdio: "pipe" });
}

interface ExitResizeOptions {
  label: string;
  from: readonly [number, number];
  to: readonly [number, number];
  preLines: number;
  exitMode: "ctrl-d" | "sigterm";
  settleMs: number;
  streamWhileOpen?: string;
}

interface ExitResizeResult {
  rc: number;
  esc3jCount: number;
  missingPre: number[];
  scrollback: string;
  altAfter: string;
  footerLeaked: boolean;
  tracePath: string;
}

async function runExitAfterResize(opts: ExitResizeOptions): Promise<ExitResizeResult> {
  const home = createIsolatedTestHome("fx-ctrlo-exit-resize-");
  const { workspace, tracePath, rawPath, pidPath, exitPath } = initProfile(home);
  const firstReply = "CONV_LINE_1\nCONV_SENTINEL_MID\nCONV_LINE_3";
  let held: ReturnType<typeof heldFakeGatewayFinalText> | null = null;
  let requests = 0;
  const gateway = startDynamicFakeGateway(async () => {
    requests += 1;
    if (requests === 1) return fakeGatewayFinalText(firstReply);
    held = heldFakeGatewayFinalText();
    return held.response;
  });

  const pre = Array.from({ length: opts.preLines }, (_, i) => `PRE_FX_LINE_${i + 1}`).join("\\n");
  const runScript = join(home, "run.sh");
  const inner = `echo $$ > ${shellQuote(pidPath)}; exec ${shellQuote(FX_BIN)}`;
  writeFileSync(
    runScript,
    [
      "#!/bin/sh",
      `printf '${pre}\\n'`,
      `/bin/sh -c ${shellQuote(inner)}`,
      `rc=$?`,
      `printf '%s' "$rc" > ${shellQuote(exitPath)}`,
      `echo "AFTER_FX_EXIT=$rc"`,
      `exec sleep 30`,
    ].join("\n") + "\n",
    { mode: 0o755 },
  );
  const cmd = shellQuote(runScript);

  let session: TmuxSession | undefined;
  let keepHome = false;
  try {
    session = await TmuxSession.create({
      cmd,
      cwd: workspace,
      env: makeEnv(home, gateway, tracePath),
      width: opts.from[0],
      height: opts.from[1],
      isolated: true,
      remainOnExit: true,
      minimumHistoryLines: 2000,
    });
    session.run(["set-option", "-w", "-t", session.name, "window-size", "manual"], { stdio: "pipe" });
    await session.waitForComposer(TIMEOUT);

    await session.sendText("hello");
    await session.waitForReplyAndTurnEnd("CONV_SENTINEL_MID", TIMEOUT);

    if (opts.streamWhileOpen !== undefined) {
      await session.sendText("more");
      await waitForCondition(() => held !== null, `${opts.label}: second request received`);
    }

    await session.sendKeys("C-o");
    await waitForCondition(() => alternateOn(session!) === "1", `${opts.label}: alternate screen active`);

    session.startPaneOutputCapture(rawPath);
    await Bun.sleep(25);

    await session.resizeWindow(opts.to[0], opts.to[1], opts.settleMs);
    if (opts.settleMs >= 200) {
      await waitForCondition(
        () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("settled_reset_committed"),
        `${opts.label}: resize settle in trace`,
        5_000,
      );
    }

    if (opts.streamWhileOpen !== undefined) {
      held!.release(opts.streamWhileOpen);
      const tail = opts.streamWhileOpen.split("\n").pop()!;
      await waitForCondition(
        () => captureJoinedPane(session!).includes(tail),
        `${opts.label}: streamed line in full transcript`,
      );
      await waitForCondition(
        () => existsSync(tracePath) && (readFileSync(tracePath, "utf8").match(/content_dirty/g)?.length ?? 0) >= 2,
        `${opts.label}: content revision updated`,
      );
      await Bun.sleep(150);
    }

    if (opts.exitMode === "ctrl-d") {
      await session.sendKeys("C-d");
    } else {
      await waitForCondition(() => existsSync(pidPath), `${opts.label}: fx pid file`);
      const pid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);
      process.kill(pid, "SIGTERM");
    }

    await waitForCondition(
      () => existsSync(exitPath) && captureJoinedScrollback(session!).includes("AFTER_FX_EXIT="),
      `${opts.label}: fx exit`,
    );
    await Bun.sleep(60);
    stopPaneOutputCapture(session);

    const rc = Number.parseInt(readFileSync(exitPath, "utf8").trim(), 10);
    const raw = existsSync(rawPath) ? readFileSync(rawPath).toString("latin1") : "";
    const esc3jCount = raw.split("\x1b[3J").length - 1;
    const scrollback = captureJoinedScrollback(session);
    const missingPre = Array.from({ length: opts.preLines }, (_, i) => i + 1).filter(
      (i) => !scrollback.includes(`PRE_FX_LINE_${i}`),
    );
    const altAfter = alternateOn(session);
    const footerLeaked = scrollback.includes("auto · gpt-5") || /^[ \t]*┃[ \t]*$/m.test(scrollback);

    return { rc, esc3jCount, missingPre, scrollback, altAfter, footerLeaked, tracePath };
  } catch (err) {
    keepHome = true;
    throw new Error(`${opts.label} failed (trace: ${tracePath}): ${err instanceof Error ? err.message : String(err)}`);
  } finally {
    held?.dispose();
    if (session) await session.kill();
    gateway.stop();
    if (!keepHome) cleanupIsolatedTestHome(home);
  }
}

async function runPool<T>(items: readonly T[], concurrency: number, worker: (item: T) => Promise<void>): Promise<void> {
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

describe.skipIf(!hasTmux)("Ctrl+O exit after resize preserves scrollback", () => {
  test("Ctrl+D after settled resizes with unchanged content preserves pre-fx scrollback without ESC[3J", async () => {
    const cases: Array<{ label: string; from: [number, number]; to: [number, number]; preLines: number }> = [
      { label: "width-only", from: [100, 30], to: [60, 30], preLines: 12 },
      { label: "height-only", from: [100, 30], to: [100, 16], preLines: 12 },
      { label: "shrink-45x12", from: [100, 30], to: [45, 12], preLines: 12 },
      { label: "shrink-80x20", from: [100, 30], to: [80, 20], preLines: 12 },
      { label: "shrink-54x12", from: [80, 24], to: [54, 12], preLines: 3 },
      { label: "grow-120x35", from: [100, 30], to: [120, 35], preLines: 12 },
      { label: "tiny-15x3", from: [300, 100], to: [15, 3], preLines: 3 },
    ];
    await runPool(cases, 4, async (c) => {
      const r = await runExitAfterResize({
        label: c.label,
        from: c.from,
        to: c.to,
        preLines: c.preLines,
        exitMode: "ctrl-d",
        settleMs: 350,
      });
      expect(r.rc, `${c.label} exit code`).toBe(0);
      expect(r.altAfter, `${c.label} left alternate screen`).toBe("0");
      expect(r.esc3jCount, `${c.label} emitted ESC[3J`).toBe(0);
      expect(r.missingPre, `${c.label} missing pre-fx lines`).toEqual([]);
      expect(r.scrollback, `${c.label} kept conversation`).toContain("CONV_SENTINEL_MID");
      expect(r.footerLeaked, `${c.label} leaked footer`).toBe(false);
    });
  }, 60_000);

  test("SIGTERM after settled resize with unchanged content preserves pre-fx scrollback", async () => {
    const r = await runExitAfterResize({
      label: "sigterm-80x20",
      from: [100, 30],
      to: [80, 20],
      preLines: 12,
      exitMode: "sigterm",
      settleMs: 350,
    });
    expect(r.rc).toBe(143);
    expect(r.altAfter).toBe("0");
    expect(r.esc3jCount).toBe(0);
    expect(r.missingPre).toEqual([]);
    expect(r.scrollback).toContain("CONV_SENTINEL_MID");
    expect(r.footerLeaked).toBe(false);
  }, 30_000);

  test("Ctrl+D after settled resize with new content arriving while Ctrl+O is open flushes owed rows", async () => {
    const r = await runExitAfterResize({
      label: "new-content-80x20",
      from: [100, 30],
      to: [80, 20],
      preLines: 12,
      exitMode: "ctrl-d",
      settleMs: 350,
      streamWhileOpen: "STREAMED_WHILE_OPEN_1\nSTREAMED_WHILE_OPEN_END",
    });
    expect(r.rc).toBe(0);
    expect(r.altAfter).toBe("0");
    expect(r.scrollback).toContain("CONV_SENTINEL_MID");
    expect(r.scrollback).toContain("STREAMED_WHILE_OPEN_1");
    expect(r.scrollback).toContain("STREAMED_WHILE_OPEN_END");
    expect(r.footerLeaked).toBe(false);
  }, 30_000);

  test("interactive Esc from Ctrl+O after settled resize still repaints primary cleanly", async () => {
    const home = createIsolatedTestHome("fx-ctrlo-esc-resize-");
    const { workspace, tracePath, rawPath } = initProfile(home);
    const gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("CONV_LINE_1\nCONV_ESC_KEEP\nCONV_LINE_3"));
    let session: TmuxSession | undefined;
    try {
      session = await TmuxSession.create({
        cwd: workspace,
        env: makeEnv(home, gateway, tracePath),
        width: 100,
        height: 30,
        isolated: true,
        remainOnExit: true,
      });
      session.run(["set-option", "-w", "-t", session.name, "window-size", "manual"], { stdio: "pipe" });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("hello");
      await session.waitForReplyAndTurnEnd("CONV_ESC_KEEP", TIMEOUT);

      await session.sendKeys("C-o");
      await waitForCondition(() => alternateOn(session!) === "1", "esc: alternate screen active");
      session.startPaneOutputCapture(rawPath);
      await Bun.sleep(25);

      await session.resizeWindow(60, 18, 350);
      await waitForCondition(
        () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("settled_reset_committed"),
        "esc: resize settle",
        5_000,
      );

      await session.sendKeys("Escape");
      await waitForCondition(() => alternateOn(session!) === "0", "esc: left alternate screen");
      await session.waitForComposer(TIMEOUT);
      await Bun.sleep(80);
      stopPaneOutputCapture(session);

      const raw = existsSync(rawPath) ? readFileSync(rawPath).toString("latin1") : "";
      expect(raw).toContain("\x1b[3J");
      expect(captureJoinedScrollback(session)).toContain("CONV_ESC_KEEP");
      expect(existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("close_full_transcript restore=resized")).toBe(true);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 30_000);

  test("Ctrl+Z, resize while suspended, fg into Ctrl+O, and Ctrl+D preserves pre-fx scrollback", async () => {
    const home = createIsolatedTestHome("fx-ctrlo-ctrlz-resize-");
    const { workspace, tracePath, rawPath } = initProfile(home);
    const gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("CONV_CTRLZ_KEEP"));
    let session: TmuxSession | undefined;
    try {
      session = await TmuxSession.create({
        cmd: "/bin/sh -i",
        cwd: workspace,
        env: { ...makeEnv(home, gateway, tracePath), PS1: "FG_SHELL> ", ENV: "/dev/null" },
        width: 100,
        height: 30,
        isolated: true,
        remainOnExit: true,
        minimumHistoryLines: 2000,
      });
      session.run(["set-option", "-w", "-t", session.name, "window-size", "manual"], { stdio: "pipe" });
      await session.waitForText("FG_SHELL>", TIMEOUT);
      await session.sendText("printf 'PRE_Z_1\\nPRE_Z_2\\nPRE_Z_3\\nPRE_Z_4\\n'");
      await session.waitForText("PRE_Z_4", TIMEOUT);
      await session.sendText(shellQuote(FX_BIN));
      await session.waitForComposer(TIMEOUT);
      await session.sendText("hello");
      await session.waitForReplyAndTurnEnd("CONV_CTRLZ_KEEP", TIMEOUT);

      await session.sendKeys("C-o");
      await waitForCondition(() => alternateOn(session!) === "1", "ctrlz: alternate screen active");
      await session.resizeWindow(72, 22, 350);

      await session.sendKeys("C-z");
      await waitForCondition(() => alternateOn(session!) === "0", "ctrlz: suspended to shell");
      await session.waitForPane((pane) => pane.trimEnd().endsWith("FG_SHELL>"), TIMEOUT);

      await session.resizeWindow(60, 18, 150);
      session.startPaneOutputCapture(rawPath);
      await Bun.sleep(25);

      await session.sendText("fg");
      await waitForCondition(() => alternateOn(session!) === "1", "ctrlz: fg restored alt screen");
      await Bun.sleep(100);

      await session.sendKeys("C-d");
      await waitForCondition(() => alternateOn(session!) === "0", "ctrlz: exited alt screen");
      await session.waitForPane((pane) => pane.trimEnd().endsWith("FG_SHELL>"), TIMEOUT);
      await Bun.sleep(60);
      stopPaneOutputCapture(session);

      const raw = existsSync(rawPath) ? readFileSync(rawPath).toString("latin1") : "";
      const scrollback = captureJoinedScrollback(session);
      expect(raw).not.toContain("\x1b[3J");
      for (const marker of ["PRE_Z_1", "PRE_Z_2", "PRE_Z_3", "PRE_Z_4", "CONV_CTRLZ_KEEP"]) {
        expect(scrollback, `missing ${marker}`).toContain(marker);
      }
    } finally {
      if (session) await session.kill();
      gateway.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 30_000);

  test("fixed-seed randomized resize and exit trials preserve contract", async () => {
    const initialSizes: Array<[number, number]> = [
      [80, 24],
      [100, 30],
      [120, 36],
      [140, 40],
    ];
    const seeds = Array.from({ length: 20 }, (_, i) => i + 1);
    await runPool(seeds, 5, async (seed) => {
      const rand = mulberry32(0x517cc1b7 ^ (seed * 0x9e3779b1));
      const from = initialSizes[Math.floor(rand() * initialSizes.length)]!;
      const candidates: Array<[number, number]> = [
        [54, 12],
        [45, 12],
        [120, 35],
        [150, 42],
        [from[0], 14],
        [50, from[1]],
        [15, 3],
      ].filter(([c, r]) => c !== from[0] || r !== from[1]);
      const to = candidates[Math.floor(rand() * candidates.length)]!;
      const exitMode: "ctrl-d" | "sigterm" = rand() < 0.7 ? "ctrl-d" : "sigterm";
      const settled = rand() < 0.75;
      const newReply = settled && to[1] >= 12 && rand() < 0.35;
      const preLines = to[1] <= 3 ? 3 : 8;
      const streamed = newReply ? `FUZZ_STREAM_${seed}_A\nFUZZ_STREAM_${seed}_B` : undefined;
      const steps = `seed=${seed} from=${from[0]}x${from[1]} to=${to[0]}x${to[1]} exit=${exitMode} settled=${settled} newReply=${newReply}`;

      const r = await runExitAfterResize({
        label: `fuzz-${seed}`,
        from,
        to,
        preLines,
        exitMode,
        settleMs: settled ? 350 : 15,
        streamWhileOpen: streamed,
      });

      const expectedRc = exitMode === "ctrl-d" ? 0 : 143;
      expect(r.rc, `${steps} rc`).toBe(expectedRc);
      expect(r.altAfter, `${steps} altAfter`).toBe("0");
      expect(r.footerLeaked, `${steps} footerLeaked`).toBe(false);
      expect(r.scrollback, `${steps} base conversation`).toContain("CONV_SENTINEL_MID");
      if (newReply) {
        expect(r.scrollback, `${steps} streamed reply`).toContain(`FUZZ_STREAM_${seed}_B`);
      } else {
        expect(r.esc3jCount, `${steps} ESC[3J`).toBe(0);
        expect(r.missingPre, `${steps} missingPre`).toEqual([]);
      }
    });
  }, 120_000);
});
