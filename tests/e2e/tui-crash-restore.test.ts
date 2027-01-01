import { describe, expect, test } from "bun:test";
import { execFileSync, spawnSync } from "node:child_process";
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  fxChildEnv,
} from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { PtySession } from "./pty-session";
import { terminalModeWithoutPendin } from "./terminal-mode";
import {
  FAKE_GATEWAY_MODEL,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  tmuxAvailable,
  TmuxSession,
} from "./tmux-helpers";

process.env.FX_E2E_DISABLE_DOTENV = "1";

const READY_TIMEOUT_MS = 15_000;
const EXIT_TIMEOUT_MS = 10_000;
const TEST_TIMEOUT_MS = 45_000;
const POLL_MS = 10;

// Mirrors `src/core/app/app_lifecycle.zig:50-54`.
// Note: `abnormal_exit_restore` intentionally emits `\x1b[<u` TWICE in a single
// restore write (once before `\x1b[?1049l` for split alt-screen stacks, once
// after `\x1b[?5522l` for the main screen).
const ABNORMAL_RESTORE_HEAD =
  "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>";
const ABNORMAL_RESTORE_NON_TMUX = `${ABNORMAL_RESTORE_HEAD}\x1b[<u\x1b[?1049l`;
const CRASH_NOTICE_PREFIX = "fx: crash report saved to";
const STARTUP_BANNER = "Run /help for commands";

// Keeps stdin attached to the PTY slave when launching `fx` as a child so we
// can capture its exact PID, merge stderr onto the same PTY slave (`2>&1`) to
// preserve write ordering between restore escapes and crash notices, and read
// `stty -g` before `fx` starts and after it exits while the slave is still open.
const PTY_WRAPPER = [
  'prefix="$1"',
  'bin="$2"',
  "shift 2",
  'stty -g > "$prefix.before.tmp" && mv "$prefix.before.tmp" "$prefix.before"',
  "exec 3<&0",
  '"$bin" "$@" <&3 2>&1 3<&- &',
  "pid=$!",
  'printf \'%s\\n\' "$pid" > "$prefix.pid.tmp" && mv "$prefix.pid.tmp" "$prefix.pid"',
  'wait "$pid"',
  "rc=$?",
  'stty -g > "$prefix.after.tmp" && mv "$prefix.after.tmp" "$prefix.after"',
  'printf \'%s\\n\' "$rc" > "$prefix.rc.tmp" && mv "$prefix.rc.tmp" "$prefix.rc"',
  'exit "$rc"',
].join("\n");

function countOccurrences(haystack: string, needle: string): number {
  return haystack.split(needle).length - 1;
}

function killExactPid(pid: number | null, signal: NodeJS.Signals = "SIGKILL"): void {
  if (pid === null || !Number.isInteger(pid) || pid <= 0) return;
  try {
    process.kill(pid, signal);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | undefined)?.code;
    if (code !== "ESRCH") throw err;
  }
}

async function pollUntil<T>(
  check: () => T | null | false | undefined,
  timeoutMs: number,
  label: string,
): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = check();
    if (value) return value;
    if (Date.now() >= deadline) {
      throw new Error(`timed out after ${timeoutMs}ms waiting for ${label}`);
    }
    await Bun.sleep(POLL_MS);
  }
}

function readTtyState(ttyPath: string): string | null {
  let fd = -1;
  try {
    fd = openSync(ttyPath, fsConstants.O_RDONLY | fsConstants.O_NOCTTY);
    return execFileSync("stty", ["-a"], {
      stdio: [fd, "pipe", "pipe"],
      encoding: "utf8",
      timeout: 5_000,
    });
  } catch {
    return null;
  } finally {
    if (fd >= 0) {
      try {
        closeSync(fd);
      } catch {}
    }
  }
}

function isRawMode(sttyA: string): boolean {
  const tokens = new Set(sttyA.trim().split(/\s+/));
  return tokens.has("-echo") && tokens.has("-icanon");
}

function baseFxEnv(
  home: string,
  tracePath: string,
  gateway: { baseUrl: string; chatUrl: string },
  extra: Record<string, string> = {},
): Record<string, string> {
  return {
    PATH: "/usr/bin:/bin",
    HOME: home,
    TERM: "xterm-256color",
    COLORTERM: "truecolor",
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_NO_OPEN_BROWSER: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    AI_GATEWAY_API_KEY: "crash-restore-e2e-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_TRACE: "1",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "app,shutdown,input",
    ...extra,
  };
}

type PtyCrashRun = {
  root: string;
  home: string;
  workspace: string;
  prefix: string;
  ttyPath: string;
  tracePath: string;
  pty: PtySession;
  fxPid: number;
  sttyBefore: string;
  waitForDone: () => Promise<{ rc: number; sttyAfter: string }>;
  dispose: () => Promise<void>;
};

async function launchFxInPty(
  extraEnv: Record<string, string> = {},
  args: string[] = [],
): Promise<PtyCrashRun> {
  const root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const ptyDir = join(root, "pty");
  const prefix = join(root, "wrap");
  const tracePath = join(root, "trace.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(ptyDir, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
  );

  const gateway = startFakeGateway([]);
  let pty: PtySession | null = null;
  let fxPid: number | null = null;
  const dispose = async () => {
    killExactPid(fxPid, "SIGKILL");
    await pty?.dispose();
    gateway.stop();
    cleanupIsolatedTestHome(root);
  };

  try {
    pty = await PtySession.launch({
      bin: "/bin/sh",
      args: ["-c", PTY_WRAPPER, "sh", prefix, FX_BIN, ...args],
      env: baseFxEnv(home, tracePath, gateway, extraEnv),
      cwd: workspace,
      dir: ptyDir,
      cols: 100,
      rows: 30,
    });
    const ttyPath = readFileSync(join(ptyDir, "tty"), "utf8").trim();

    const pidText = await pollUntil(
      () => (existsSync(`${prefix}.pid`) ? readFileSync(`${prefix}.pid`, "utf8").trim() : null),
      READY_TIMEOUT_MS,
      `fx pid file (stderr=${pty.stderr()})`,
    );
    fxPid = Number(pidText);
    expect(Number.isInteger(fxPid) && fxPid > 0).toBe(true);

    const sttyBefore = await pollUntil(
      () => (existsSync(`${prefix}.before`) ? readFileSync(`${prefix}.before`, "utf8").trim() : null),
      READY_TIMEOUT_MS,
      "initial stty -g snapshot",
    );
    expect(sttyBefore.length).toBeGreaterThan(0);

    await pollUntil(
      () => {
        if (pty!.exited()) {
          throw new Error(
            `fx exited early before raw mode/startup: ${JSON.stringify(pty!.exited())} output=${JSON.stringify(pty!.output().slice(-500))} stderr=${JSON.stringify(pty!.stderr())}`,
          );
        }
        const state = readTtyState(ttyPath);
        if (!state || !isRawMode(state)) return false;
        return pty!.output().includes(STARTUP_BANNER);
      },
      READY_TIMEOUT_MS,
      `raw mode (ECHO/ICANON off) and startup banner (output=${JSON.stringify(pty.output().slice(-300))})`,
    );

    // Let the initial paint frame finish draining so no stray startup escape
    // lands in the post-signal slice.
    expect(await pty.waitForQuietOutput(150, 3_000)).toBe(true);

    return {
      root,
      home,
      workspace,
      prefix,
      ttyPath,
      tracePath,
      pty,
      fxPid,
      sttyBefore,
      waitForDone: async () => {
        const exit = await pty!.waitForExit(EXIT_TIMEOUT_MS);
        expect(exit).not.toBeNull();
        const rcText = await pollUntil(
          () => (existsSync(`${prefix}.rc`) ? readFileSync(`${prefix}.rc`, "utf8").trim() : null),
          EXIT_TIMEOUT_MS,
          "wrapper exit code",
        );
        const sttyAfter = await pollUntil(
          () => (existsSync(`${prefix}.after`) ? readFileSync(`${prefix}.after`, "utf8").trim() : null),
          EXIT_TIMEOUT_MS,
          "post-exit stty -g snapshot",
        );
        return { rc: Number(rcText), sttyAfter };
      },
      dispose,
    };
  } catch (err) {
    await dispose();
    throw err;
  }
}

function crashReportPath(home: string): string {
  return join(home, ".fx", "diagnostics", "last-crash.jsonl");
}

describe("TUI terminal restoration on crash", () => {
  test(
    "1. inline raw-mode SIGSEGV exits 134, restores stty -g, emits restore escapes once before crash notice, and writes last-crash.jsonl",
    async () => {
      const run = await launchFxInPty();
      try {
        const mark = run.pty.output().length;
        process.kill(run.fxPid, "SIGSEGV");
        const { rc, sttyAfter } = await run.waitForDone();
        const post = run.pty.output().slice(mark);

        // Verify crash handler actually ran first.
        expect(rc).toBe(134);
        const report = crashReportPath(run.home);
        expect(existsSync(report)).toBe(true);
        expect(statSync(report).mode & 0o777).toBe(0o600);
        const noticeIdx = post.indexOf(CRASH_NOTICE_PREFIX);
        expect(noticeIdx).toBeGreaterThanOrEqual(0);

        const leaveAltIdx = post.indexOf("\x1b[?1049l");
        expect({
          tracePath: run.tracePath,
          termiosRestored:
            terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(run.sttyBefore),
          abnormalHeadCount: countOccurrences(post, ABNORMAL_RESTORE_HEAD),
          syncOffCount: countOccurrences(post, "\x1b[?2026l"),
          leaveAltCount: countOccurrences(post, "\x1b[?1049l"),
          pasteOffCount: countOccurrences(post, "\x1b[?2004l"),
          cursorShowCount: countOccurrences(post, "\x1b[?25h"),
          wrapOnCount: countOccurrences(post, "\x1b[?7h"),
          kittyPopBeforeAltCount: countOccurrences(post, "\x1b[<u\x1b[?1049l"),
          kittyPopAfterClipboardCount: countOccurrences(post, "\x1b[?5522l\x1b[<u"),
          leaveAltBeforeNotice: leaveAltIdx >= 0 && leaveAltIdx < noticeIdx,
        }).toEqual({
          tracePath: run.tracePath,
          termiosRestored: true,
          abnormalHeadCount: 1,
          syncOffCount: 1,
          leaveAltCount: 1,
          pasteOffCount: 1,
          cursorShowCount: 1,
          wrapOnCount: 1,
          kittyPopBeforeAltCount: 1,
          kittyPopAfterClipboardCount: 1,
          leaveAltBeforeNotice: true,
        });
      } finally {
        await run.dispose();
      }
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "2. alt-screen (Ctrl+O) SIGSEGV restores termios and emits \\x1b[?1049l once before crash notice",
    async () => {
      const run = await launchFxInPty();
      try {
        const beforeAlt = run.pty.output().length;
        run.pty.write("\x0f");
        const enteredAlt = await run.pty.waitForOutput(
          (out) => out.slice(beforeAlt).includes("\x1b[?1049h"),
          READY_TIMEOUT_MS,
        );
        expect(enteredAlt).toBe(true);
        expect(await run.pty.waitForQuietOutput(150, 3_000)).toBe(true);

        const mark = run.pty.output().length;
        process.kill(run.fxPid, "SIGSEGV");
        const { rc, sttyAfter } = await run.waitForDone();
        const post = run.pty.output().slice(mark);

        expect(rc).toBe(134);
        const noticeIdx = post.indexOf(CRASH_NOTICE_PREFIX);
        expect(noticeIdx).toBeGreaterThanOrEqual(0);
        const leaveAltIdx = post.indexOf("\x1b[?1049l");

        expect({
          tracePath: run.tracePath,
          termiosRestored:
            terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(run.sttyBefore),
          leaveAltCount: countOccurrences(post, "\x1b[?1049l"),
          leaveAltBeforeNotice: leaveAltIdx >= 0 && leaveAltIdx < noticeIdx,
        }).toEqual({
          tracePath: run.tracePath,
          termiosRestored: true,
          leaveAltCount: 1,
          leaveAltBeforeNotice: true,
        });
      } finally {
        await run.dispose();
      }
    },
    TEST_TIMEOUT_MS,
  );

  test.skipIf(!tmuxAvailable())(
    "3. real isolated tmux smoke test leaves alt-screen (alternate_on=0) and returns to a responsive shell after SIGSEGV",
    async () => {
      const root = realpathSync(createIsolatedTestHome());
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const prefix = join(root, "tmux-wrap");
      const tracePath = join(root, "trace.log");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );
      writeFileSync(stderrPath, "");

      const gateway = startFakeGateway([]);
      // Non-interactive shell after `fx` so readline/libedit cannot mask a stuck
      // raw-mode TTY when echoing a command back.
      const wrapperPath = join(root, "run-tmux.sh");
      writeFileSync(
        wrapperPath,
        [
          "#!/bin/sh",
          `stty -g > ${shellQuote(`${prefix}.before.tmp`)} && mv ${shellQuote(`${prefix}.before.tmp`)} ${shellQuote(`${prefix}.before`)}`,
          "exec 3<&0",
          `${shellQuote(FX_BIN)} <&3 3<&- &`,
          "pid=$!",
          `printf '%s\\n' "$pid" > ${shellQuote(`${prefix}.pid.tmp`)} && mv ${shellQuote(`${prefix}.pid.tmp`)} ${shellQuote(`${prefix}.pid`)}`,
          'wait "$pid"',
          "rc=$?",
          `stty -g > ${shellQuote(`${prefix}.after.tmp`)} && mv ${shellQuote(`${prefix}.after.tmp`)} ${shellQuote(`${prefix}.after`)}`,
          `printf '%s\\n' "$rc" > ${shellQuote(`${prefix}.rc.tmp`)} && mv ${shellQuote(`${prefix}.rc.tmp`)} ${shellQuote(`${prefix}.rc`)}`,
          'printf \'__TMUX_FX_EXITED_%s__\\n\' "$rc"',
          "exec /bin/sh",
          "",
        ].join("\n"),
      );

      let session: TmuxSession | null = null;
      let fxPid: number | null = null;
      try {
        session = await TmuxSession.create({
          cmd: `/bin/sh ${shellQuote(wrapperPath)}`,
          cwd: workspace,
          env: baseFxEnv(home, tracePath, gateway),
          stderrPath,
          width: 100,
          height: 30,
          isolated: true,
        });
        await session.waitForComposer(READY_TIMEOUT_MS);
        const pidText = await pollUntil(
          () => (existsSync(`${prefix}.pid`) ? readFileSync(`${prefix}.pid`, "utf8").trim() : null),
          READY_TIMEOUT_MS,
          "tmux fx pid",
        );
        fxPid = Number(pidText);
        const sttyBefore = readFileSync(`${prefix}.before`, "utf8").trim();

        const alternateOn = () =>
          session!
            .run(["display-message", "-p", "-t", `${session!.name}:0.0`, "#{alternate_on}"], {
              encoding: "utf8",
            })
            .trim();

        await session.sendKeys("C-o");
        await pollUntil(() => alternateOn() === "1", READY_TIMEOUT_MS, "tmux alternate_on == 1");

        process.kill(fxPid, "SIGSEGV");
        const rcText = await pollUntil(
          () => (existsSync(`${prefix}.rc`) ? readFileSync(`${prefix}.rc`, "utf8").trim() : null),
          EXIT_TIMEOUT_MS,
          "tmux fx exit code",
        );
        expect(Number(rcText)).toBe(134);

        const sttyAfter = readFileSync(`${prefix}.after`, "utf8").trim();
        await pollUntil(
          () =>
            alternateOn() === "0" ||
            session!
              .run(["capture-pane", "-p", "-t", `${session!.name}:0.0`], { encoding: "utf8" })
              .includes("__TMUX_FX_EXITED_134__"),
          EXIT_TIMEOUT_MS,
          "tmux alternate_on == 0 or exit marker",
        );
        const altAfter = alternateOn();
        expect({
          tracePath,
          alternateOn: altAfter,
          termiosRestored:
            terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(sttyBefore),
        }).toEqual({
          tracePath,
          alternateOn: "0",
          termiosRestored: true,
        });

        await session.sendText('echo TMUX_AFTER"_"CRASH_OK');
        await session.waitForText("TMUX_AFTER_CRASH_OK", EXIT_TIMEOUT_MS);
      } finally {
        killExactPid(fxPid, "SIGKILL");
        await session?.kill();
        gateway.stop();
        cleanupIsolatedTestHome(root);
      }
    },
    TEST_TIMEOUT_MS,
  );

  for (const sig of ["SIGBUS", "SIGILL", "SIGFPE"] as const) {
    test(
      `4. ${sig} restores termios and emits restore escapes once`,
      async () => {
        const run = await launchFxInPty();
        try {
          const mark = run.pty.output().length;
          process.kill(run.fxPid, sig);
          const { rc, sttyAfter } = await run.waitForDone();
          const post = run.pty.output().slice(mark);

          expect(rc).toBe(134);
          expect(post).toContain(CRASH_NOTICE_PREFIX);
          expect({
            signal: sig,
            tracePath: run.tracePath,
            termiosRestored:
              terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(run.sttyBefore),
            abnormalHeadCount: countOccurrences(post, ABNORMAL_RESTORE_HEAD),
            leaveAltCount: countOccurrences(post, "\x1b[?1049l"),
            pasteOffCount: countOccurrences(post, "\x1b[?2004l"),
            cursorShowCount: countOccurrences(post, "\x1b[?25h"),
          }).toEqual({
            signal: sig,
            tracePath: run.tracePath,
            termiosRestored: true,
            abnormalHeadCount: 1,
            leaveAltCount: 1,
            pasteOffCount: 1,
            cursorShowCount: 1,
          });
        } finally {
          await run.dispose();
        }
      },
      TEST_TIMEOUT_MS,
    );
  }

  test(
    "5. non-TUI SIGSEGV (piped fx ask waiting on fake gateway) emits 0 restore ANSI escapes",
    async () => {
      const root = realpathSync(createIsolatedTestHome());
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );

      let requestArrived = false;
      const gateway = startDynamicFakeGateway(() => {
        requestArrived = true;
        return new Promise<Response>(() => {});
      });

      const child = spawnFx(["ask", "hold until crash"], {
        cwd: workspace,
        stdio: ["pipe", "pipe", "pipe"],
        env: fxChildEnv({
          HOME: home,
          FX_SOUND: "0",
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_NO_OPEN_BROWSER: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_E2E_DISABLE_DOTENV: "1",
          AI_GATEWAY_API_KEY: "crash-restore-e2e-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "app,shutdown",
        }),
      });
      let stdout = "";
      let stderr = "";
      child.stdout?.on("data", (chunk: Buffer) => {
        stdout += chunk.toString("utf8");
      });
      child.stderr?.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8");
      });
      const exited = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolve) => {
        child.once("close", (code, signal) => resolve({ code, signal }));
      });
      let done = false;
      void exited.then(() => {
        done = true;
      });

      try {
        await pollUntil(
          () => {
            if (done) {
              throw new Error(`fx ask exited before hitting gateway: stdout=${stdout} stderr=${stderr}`);
            }
            return requestArrived;
          },
          READY_TIMEOUT_MS,
          "fx ask request to hit fake gateway",
        );

        process.kill(child.pid!, "SIGSEGV");
        const status = await pollUntil(
          () => (done ? true : null),
          EXIT_TIMEOUT_MS,
          "fx ask exit after SIGSEGV",
        ).then(() => exited);

        expect(status.code === 134 || status.signal === "SIGABRT").toBe(true);
        // `fx ask` hits `handleSegfault` (`SIGABRT`) without calling `crash_panic.prepare`,
        // so Zig prints the fault message without writing `last-crash.jsonl`.
        expect(stderr).toContain("Segmentation fault");
        const combined = stdout + stderr;
        for (const seq of ["\x1b[?1049l", "\x1b[?2004l", "\x1b[?25h", "\x1b[?2026l"]) {
          expect(countOccurrences(combined, seq)).toBe(0);
        }
      } finally {
        killExactPid(child.pid ?? null, "SIGKILL");
        gateway.stop();
        await exited.catch(() => {});
        cleanupIsolatedTestHome(root);
      }
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "6. mid-shutdown race (FX_TEST_SHUTDOWN_RELEASE_HELD) restores termios and emits abnormal restore sentinel once",
    async () => {
      const barrierRoot = realpathSync(createIsolatedTestHome());
      const heldPath = join(barrierRoot, "shutdown.held");
      const releasePath = join(barrierRoot, "shutdown.release");
      const run = await launchFxInPty({
        FX_TEST_SHUTDOWN_RELEASE_HELD: heldPath,
        FX_TEST_SHUTDOWN_RELEASE_RELEASE: releasePath,
      });
      try {
        run.pty.write("/exit\r");
        await pollUntil(
          () => {
            if (run.pty.exited()) {
              throw new Error(
                `fx exited before reaching shutdown barrier: ${JSON.stringify(run.pty.exited())}`,
              );
            }
            return existsSync(heldPath);
          },
          READY_TIMEOUT_MS,
          "FX_TEST_SHUTDOWN_RELEASE_HELD marker",
        );

        // `holdBeforeDisableRawMode` pauses AFTER `restoreTerminalModesOnLeave`
        // (`normal_exit_restore`, which has no `\x1b[?1049l`) and BEFORE
        // `finishLeavingInteractiveMode` (`disableRawMode`) and `noteTerminalGivenBack`.
        const mark = run.pty.output().length;
        process.kill(run.fxPid, "SIGSEGV");
        const { rc, sttyAfter } = await run.waitForDone();
        const post = run.pty.output().slice(mark);

        expect(rc).toBe(134);
        expect({
          tracePath: run.tracePath,
          termiosRestored:
            terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(run.sttyBefore),
          abnormalRestorePostCount: countOccurrences(post, ABNORMAL_RESTORE_NON_TMUX),
          abnormalRestoreTotalCount: countOccurrences(run.pty.output(), ABNORMAL_RESTORE_NON_TMUX),
        }).toEqual({
          tracePath: run.tracePath,
          termiosRestored: true,
          abnormalRestorePostCount: 1,
          abnormalRestoreTotalCount: 1,
        });
      } finally {
        try {
          writeFileSync(releasePath, "go");
        } catch {}
        await run.dispose();
        cleanupIsolatedTestHome(barrierRoot);
      }
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "7. SIGTERM + SIGSEGV race (FX_TEST_CLOSER_FINISH_HELD) restores termios and emits abnormal restore sentinel once",
    async () => {
      const barrierRoot = realpathSync(createIsolatedTestHome());
      const closerHeld = join(barrierRoot, "closer.held");
      const closerRelease = join(barrierRoot, "closer.release");
      // Also hold the main loop's `presentCloseSignalExit` before `disableRawMode`
      // so the main thread cannot finish restoring and set `terminal_given_back`
      // before `SIGSEGV` arrives at the closer barrier.
      const shutdownHeld = join(barrierRoot, "shutdown.held");
      const shutdownRelease = join(barrierRoot, "shutdown.release");
      const run = await launchFxInPty({
        FX_TEST_CLOSER_FINISH_HELD: closerHeld,
        FX_TEST_CLOSER_FINISH_RELEASE: closerRelease,
        FX_TEST_SHUTDOWN_RELEASE_HELD: shutdownHeld,
        FX_TEST_SHUTDOWN_RELEASE_RELEASE: shutdownRelease,
      });
      try {
        process.kill(run.fxPid, "SIGTERM");
        await pollUntil(
          () => {
            if (run.pty.exited()) {
              throw new Error(
                `fx exited before hitting closer/shutdown barriers: ${JSON.stringify(run.pty.exited())}`,
              );
            }
            return existsSync(closerHeld) && existsSync(shutdownHeld);
          },
          READY_TIMEOUT_MS,
          "FX_TEST_CLOSER_FINISH_HELD and FX_TEST_SHUTDOWN_RELEASE_HELD markers",
        );

        const mark = run.pty.output().length;
        process.kill(run.fxPid, "SIGSEGV");
        writeFileSync(closerRelease, "go");
        const { rc, sttyAfter } = await run.waitForDone();
        const post = run.pty.output().slice(mark);

        expect([134, 143]).toContain(rc);
        if (rc === 134) {
          expect(existsSync(crashReportPath(run.home))).toBe(true);
        }
        expect({
          tracePath: run.tracePath,
          termiosRestored:
            terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(run.sttyBefore),
          abnormalRestorePostCount: countOccurrences(post, ABNORMAL_RESTORE_NON_TMUX),
          abnormalRestoreTotalCount: countOccurrences(run.pty.output(), ABNORMAL_RESTORE_NON_TMUX),
        }).toEqual({
          tracePath: run.tracePath,
          termiosRestored: true,
          abnormalRestorePostCount: 1,
          abnormalRestoreTotalCount: 1,
        });
      } finally {
        for (const p of [closerRelease, shutdownRelease]) {
          try {
            writeFileSync(p, "go");
          } catch {}
        }
        await run.dispose();
        cleanupIsolatedTestHome(barrierRoot);
      }
    },
    TEST_TIMEOUT_MS,
  );

  test(
    "8. background process group (tcgetpgrp != getpgrp) terminates on SIGSEGV without SIGTTOU stop or clobbering foreground TTY",
    async () => {
      const root = realpathSync(createIsolatedTestHome());
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }),
      );
      const gateway = startFakeGateway([]);
      const pyScript = `
import copy, errno, fcntl, json, os, pty, select, signal, struct, sys, termios, time

fx_bin = sys.argv[1]
cwd = sys.argv[2]
fx_env = json.loads(sys.argv[3])
DARWIN_PENDIN = 0x20000000

def norm(t):
    t = copy.deepcopy(t)
    if sys.platform == "darwin":
        t[3] &= ~DARWIN_PENDIN
    t[6] = [b[0] if isinstance(b, (bytes, bytearray)) else int(b) for b in t[6]]
    return t

r_pipe, w_pipe = os.pipe()
ctrl = os.fork()
if ctrl == 0:
    os.close(r_pipe)
    result = {}
    fx_pid = None
    master = slave = None
    sync_r = sync_w = None
    try:
        os.setsid()
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
        before = termios.tcgetattr(slave)

        sync_r, sync_w = os.pipe()
        fx_pid = os.fork()
        if fx_pid == 0:
            os.setpgid(0, 0)
            os.close(sync_w)
            os.read(sync_r, 1)
            os.close(sync_r)
            signal.signal(signal.SIGTTOU, signal.SIG_DFL)
            signal.signal(signal.SIGHUP, signal.SIG_DFL)
            os.dup2(slave, 0)
            os.dup2(slave, 1)
            os.dup2(slave, 2)
            os.close(master)
            os.close(slave)
            os.close(w_pipe)
            os.chdir(cwd)
            os.execve(fx_bin, [fx_bin], fx_env)

        os.close(sync_r)
        sync_r = None
        try:
            os.setpgid(fx_pid, fx_pid)
        except OSError as e:
            if e.errno not in (errno.EACCES, errno.ESRCH):
                raise
        os.tcsetpgrp(slave, fx_pid)
        os.write(sync_w, b"g")
        os.close(sync_w)
        sync_w = None

        buf = bytearray()
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            r, _, _ = select.select([master], [], [], 0.02)
            if r:
                try:
                    chunk = os.read(master, 4096)
                    if chunk:
                        buf.extend(chunk)
                except OSError:
                    pass
            wp, st = os.waitpid(fx_pid, os.WNOHANG | os.WUNTRACED)
            if wp == fx_pid:
                raise RuntimeError(f"fx stopped/exited before raw mode: status={st} out={bytes(buf[-300:])!r}")
            cur = termios.tcgetattr(slave)
            raw = not (cur[3] & termios.ECHO) and not (cur[3] & termios.ICANON)
            if raw and b"Run /help for commands" in buf:
                break
        else:
            raise RuntimeError(f"timed out waiting for fx raw mode: out={bytes(buf[-300:])!r}")

        # Reclaim foreground for controller pgrp, putting fx into the background.
        os.tcsetpgrp(slave, os.getpgrp())
        # Set a distinctive cooked foreground termios so any unguarded tcsetattr is caught.
        fg = copy.deepcopy(before)
        fg[3] |= termios.ECHO | termios.ICANON | termios.ISIG
        fg[6][termios.VMIN] = 7
        termios.tcsetattr(slave, termios.TCSANOW, fg)
        fg_applied = termios.tcgetattr(slave)

        # Drain any queued pre-signal bytes.
        while select.select([master], [], [], 0.05)[0]:
            try:
                if not os.read(master, 4096):
                    break
            except OSError:
                break

        result["fg_pgrp_before"] = os.tcgetpgrp(slave)
        result["ctrl_pgrp"] = os.getpgrp()
        result["fx_pgrp"] = os.getpgid(fx_pid)

        os.kill(fx_pid, signal.SIGSEGV)
        post = bytearray()
        end_deadline = time.monotonic() + 5.0
        stopped = False
        stop_sig = None
        term_sig = None
        exit_code = None
        timed_out = True
        while time.monotonic() < end_deadline:
            r, _, _ = select.select([master], [], [], 0.02)
            if r:
                try:
                    chunk = os.read(master, 4096)
                    if chunk:
                        post.extend(chunk)
                except OSError:
                    pass
            wp, st = os.waitpid(fx_pid, os.WNOHANG | os.WUNTRACED)
            if wp == fx_pid:
                timed_out = False
                if os.WIFSTOPPED(st):
                    stopped = True
                    stop_sig = os.WSTOPSIG(st)
                    os.kill(fx_pid, signal.SIGKILL)
                    os.waitpid(fx_pid, 0)
                elif os.WIFSIGNALED(st):
                    term_sig = os.WTERMSIG(st)
                elif os.WIFEXITED(st):
                    exit_code = os.WEXITSTATUS(st)
                fx_pid = None
                break

        if timed_out and fx_pid is not None:
            os.kill(fx_pid, signal.SIGKILL)
            os.waitpid(fx_pid, 0)
            fx_pid = None

        while select.select([master], [], [], 0.02)[0]:
            try:
                chunk = os.read(master, 4096)
                if not chunk:
                    break
                post.extend(chunk)
            except OSError:
                break

        after = termios.tcgetattr(slave)
        result.update({
            "stopped": stopped,
            "stop_sig": stop_sig,
            "term_sig": term_sig,
            "exit_code": exit_code,
            "timed_out": timed_out,
            "termios_clobbered": norm(after) != norm(fg_applied),
            "post_has_leave_alt": b"\\x1b[?1049l" in post,
            "post_has_paste_off": b"\\x1b[?2004l" in post,
        })
    except Exception as exc:
        result["error"] = repr(exc)
        if fx_pid is not None:
            try:
                os.kill(fx_pid, signal.SIGKILL)
                os.waitpid(fx_pid, 0)
            except OSError:
                pass
    finally:
        os.write(w_pipe, json.dumps(result).encode("utf-8"))
        os.close(w_pipe)
        for fd in (sync_r, sync_w, master, slave):
            if fd is not None:
                os.close(fd)
    os._exit(0)

os.close(w_pipe)
data = bytearray()
while True:
    chunk = os.read(r_pipe, 4096)
    if not chunk:
        break
    data.extend(chunk)
os.close(r_pipe)
_, ctrl_status = os.waitpid(ctrl, 0)
if not data:
    sys.stderr.write(f"ctrl exited without data: status={ctrl_status} signaled={os.WIFSIGNALED(ctrl_status)} sig={os.WTERMSIG(ctrl_status) if os.WIFSIGNALED(ctrl_status) else None}\\n")
    sys.exit(2)
sys.stdout.write(data.decode("utf-8"))
`;
      try {
        const res = spawnSync(
          "python3",
          ["-c", pyScript, FX_BIN, workspace, JSON.stringify(baseFxEnv(home, tracePath, gateway))],
          {
            encoding: "utf8",
            timeout: 30_000,
            env: { PATH: "/usr/bin:/bin", HOME: home },
          },
        );
        expect({ status: res.status, signal: res.signal, stderr: res.stderr }).toEqual({
          status: 0,
          signal: null,
          stderr: "",
        });
        const parsed = JSON.parse(res.stdout) as Record<string, unknown>;
        expect(parsed.error).toBeUndefined();
        expect(parsed.fg_pgrp_before).toBe(parsed.ctrl_pgrp);
        expect(parsed.fx_pgrp).not.toBe(parsed.ctrl_pgrp);
        expect({
          tracePath,
          stopped: parsed.stopped,
          stop_sig: parsed.stop_sig,
          timed_out: parsed.timed_out,
          term_sig: parsed.term_sig,
          termios_clobbered: parsed.termios_clobbered,
          post_has_leave_alt: parsed.post_has_leave_alt,
          post_has_paste_off: parsed.post_has_paste_off,
        }).toEqual({
          tracePath,
          stopped: false,
          stop_sig: null,
          timed_out: false,
          term_sig: 6, // SIGABRT from defaultHandleSegfault
          termios_clobbered: false,
          post_has_leave_alt: false,
          post_has_paste_off: false,
        });
      } finally {
        gateway.stop();
        cleanupIsolatedTestHome(root);
      }
    },
    TEST_TIMEOUT_MS,
  );
});
