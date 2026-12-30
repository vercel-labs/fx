import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
} from "../evals/eval-helpers";
import { PtySession } from "./pty-session";
import { terminalModeWithoutPendin } from "./terminal-mode";
import { FAKE_GATEWAY_MODEL, startFakeGateway } from "./tmux-helpers";

process.env.FX_E2E_DISABLE_DOTENV = "1";

const SEEDS = Array.from({ length: 24 }, (_, i) => (0x6372_6173 + i * 7919) >>> 0);
const READY_TIMEOUT_MS = 15_000;
const EXIT_TIMEOUT_MS = 10_000;
const POLL_MS = 10;

// Mirrors `src/core/app/app_lifecycle.zig:50-55`.
const ABNORMAL_RESTORE_HEAD =
  "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>";
const ABNORMAL_RESTORE_NON_TMUX = `${ABNORMAL_RESTORE_HEAD}\x1b[<u\x1b[?1049l`;
const ABNORMAL_RESTORE_TMUX = `${ABNORMAL_RESTORE_HEAD}\x1b[?1049l`;
const NORMAL_RESTORE_MARKER = `${ABNORMAL_RESTORE_HEAD}\x1b[4l`;
const PROGRESS_CLEAR = "\x1b]9;4;0;0\x1b\\";
const STARTUP_BANNER = "Run /help for commands";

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

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function pick<T>(rng: () => number, items: readonly T[]): T {
  return items[Math.floor(rng() * items.length)]!;
}

function countOccurrences(haystack: string, needle: string): number {
  return haystack.split(needle).length - 1;
}

function tryKill(pid: number, signal: NodeJS.Signals): void {
  try {
    process.kill(pid, signal);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException | undefined)?.code;
    if (code !== "ESRCH") throw err;
  }
}

function isRawMode(ttyPath: string): boolean {
  let fd = -1;
  try {
    fd = openSync(ttyPath, fsConstants.O_RDONLY | fsConstants.O_NOCTTY);
    const out = execFileSync("stty", ["-a"], {
      stdio: [fd, "pipe", "pipe"],
      encoding: "utf8",
      timeout: 5_000,
    });
    const tokens = new Set(out.trim().split(/\s+/));
    return tokens.has("-echo") && tokens.has("-icanon");
  } catch {
    return false;
  } finally {
    if (fd >= 0) {
      try {
        closeSync(fd);
      } catch {}
    }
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

type TermVariant = "xterm" | "tmux" | "ghostty";
type UiState = "idle" | "mid-typing" | "alt-screen" | "mid-menu";
type FatalSignal = "SIGSEGV" | "SIGBUS" | "SIGILL" | "SIGFPE";
type BurstKind = "none" | "winch_before" | "term_before" | "term_after" | "cont_before" | "burst";

function terminalEnv(variant: TermVariant): Record<string, string> {
  switch (variant) {
    case "xterm":
      return { TERM: "xterm-256color" };
    case "tmux":
      return { TERM: "tmux-256color", TMUX: "/tmp/fx-crash-fuzz-tmux,1,0" };
    case "ghostty":
      return { TERM: "xterm-ghostty", TERM_PROGRAM: "ghostty" };
  }
}

describe("outside fuzz: TUI terminal restoration on crash (24 fixed seeds)", () => {
  for (const [index, seed] of SEEDS.entries()) {
    test(
      `seed ${index + 1}/${SEEDS.length} (0x${seed.toString(16)}) restores termios and emits restore marker once without hanging`,
      async () => {
        const rng = mulberry32(seed);
        const variant = pick<TermVariant>(rng, ["xterm", "tmux", "ghostty"]);
        const uiState = pick<UiState>(rng, ["idle", "mid-typing", "alt-screen", "mid-menu"]);
        const fatal = pick<FatalSignal>(rng, ["SIGSEGV", "SIGBUS", "SIGILL", "SIGFPE"]);
        const burst = pick<BurstKind>(rng, [
          "none",
          "winch_before",
          "term_before",
          "term_after",
          "cont_before",
          "burst",
        ]);
        const jitterMs = Math.floor(rng() * 26); // 0..25 ms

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
        try {
          pty = await PtySession.launch({
            bin: "/bin/sh",
            args: ["-c", PTY_WRAPPER, "sh", prefix, FX_BIN],
            env: {
              PATH: "/usr/bin:/bin",
              HOME: home,
              COLORTERM: "truecolor",
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_NO_OPEN_BROWSER: "1",
              FX_TEST_SKIP_ONBOARDING: "1",
              FX_E2E_DISABLE_DOTENV: "1",
              AI_GATEWAY_API_KEY: "crash-restore-fuzz-key",
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_TRACE: "1",
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "app,shutdown,input",
              ...terminalEnv(variant),
            },
            cwd: workspace,
            dir: ptyDir,
            cols: 100,
            rows: 30,
          });
          const ttyPath = readFileSync(join(ptyDir, "tty"), "utf8").trim();
          const pidText = await pollUntil(
            () => (existsSync(`${prefix}.pid`) ? readFileSync(`${prefix}.pid`, "utf8").trim() : null),
            READY_TIMEOUT_MS,
            `seed=0x${seed.toString(16)} pid`,
          );
          fxPid = Number(pidText);
          const sttyBefore = await pollUntil(
            () =>
              existsSync(`${prefix}.before`)
                ? readFileSync(`${prefix}.before`, "utf8").trim()
                : null,
            READY_TIMEOUT_MS,
            `seed=0x${seed.toString(16)} stty.before`,
          );

          await pollUntil(
            () => {
              if (pty!.exited()) {
                throw new Error(
                  `seed=0x${seed.toString(16)} fx exited early before raw mode/startup: ${JSON.stringify(pty!.exited())} output=${JSON.stringify(pty!.output().slice(-500))} stderr=${JSON.stringify(pty!.stderr())}`,
                );
              }
              return isRawMode(ttyPath) && pty!.output().includes(STARTUP_BANNER);
            },
            READY_TIMEOUT_MS,
            `seed=0x${seed.toString(16)} raw mode + banner`,
          );

          if (uiState === "mid-typing") {
            const beforeType = pty.output().length;
            pty.write("hello");
            expect(
              await pty.waitForOutput((out) => out.slice(beforeType).includes("hello"), 5_000),
            ).toBe(true);
          } else if (uiState === "alt-screen") {
            const beforeAlt = pty.output().length;
            pty.write("\x0f");
            expect(
              await pty.waitForOutput((out) => out.slice(beforeAlt).includes("\x1b[?1049h"), 5_000),
            ).toBe(true);
          } else if (uiState === "mid-menu") {
            const beforeMenu = pty.output().length;
            pty.write("/");
            expect(await pty.waitForOutput((out) => out.length > beforeMenu, 5_000)).toBe(true);
          }

          const mark = pty.output().length;
          const pace = async (ms: number) => {
            if (ms > 0) await Bun.sleep(ms);
          };

          switch (burst) {
            case "none":
              tryKill(fxPid, fatal);
              break;
            case "winch_before":
              pty.resize(110, 34);
              await pace(jitterMs);
              tryKill(fxPid, fatal);
              break;
            case "term_before":
              tryKill(fxPid, "SIGTERM");
              await pace(jitterMs);
              tryKill(fxPid, fatal);
              break;
            case "term_after":
              tryKill(fxPid, fatal);
              await pace(jitterMs);
              tryKill(fxPid, "SIGTERM");
              break;
            case "cont_before":
              tryKill(fxPid, "SIGCONT");
              await pace(jitterMs);
              tryKill(fxPid, fatal);
              break;
            case "burst":
              pty.resize(108, 32);
              tryKill(fxPid, "SIGCONT");
              tryKill(fxPid, "SIGTERM");
              await pace(jitterMs);
              tryKill(fxPid, fatal);
              break;
          }

          const exit = await pty.waitForExit(EXIT_TIMEOUT_MS);
          const meta = { seed: `0x${seed.toString(16)}`, variant, uiState, fatal, burst, jitterMs, tracePath };
          expect({ ...meta, exited: exit !== null }).toEqual({ ...meta, exited: true });

          const sttyAfter = await pollUntil(
            () =>
              existsSync(`${prefix}.after`)
                ? readFileSync(`${prefix}.after`, "utf8").trim()
                : null,
            EXIT_TIMEOUT_MS,
            `seed=0x${seed.toString(16)} stty.after`,
          );
          const rc = Number(readFileSync(`${prefix}.rc`, "utf8").trim());
          const post = pty.output().slice(mark);

          const expectedAbnormal =
            variant === "tmux" ? ABNORMAL_RESTORE_TMUX : ABNORMAL_RESTORE_NON_TMUX;
          const abnormalCount = countOccurrences(post, expectedAbnormal);
          const normalCount = countOccurrences(post, NORMAL_RESTORE_MARKER);
          const pasteOffCount = countOccurrences(post, "\x1b[?2004l");
          const pairedWithTerm = burst === "term_before" || burst === "term_after" || burst === "burst";

          // Without SIGTERM, the crash handler must emit `abnormal_exit_restore`
          // exactly once (and `\x1b[?2004l` exactly once). When paired with
          // SIGTERM, `presentCloseSignalExit` may emit `normal_exit_restore`
          // before `noteTerminalGivenBack`, so we allow at most 1 normal + at
          // most 1 abnormal (never 0 total, never 2 abnormal double-restore).
          const restoreCountOk = pairedWithTerm
            ? abnormalCount <= 1 && normalCount <= 1 && abnormalCount + normalCount >= 1
            : abnormalCount === 1 && normalCount === 0 && pasteOffCount === 1;

          const variantSequenceOk =
            abnormalCount === 0
              ? true
              : variant === "tmux"
                ? !post.includes("\x1b[<u") && !post.includes("\x1b[?5522l")
                : variant === "ghostty"
                  ? post.includes(PROGRESS_CLEAR)
                  : true;

          expect({
            ...meta,
            rcValid: rc === 134 || (pairedWithTerm && rc === 143),
            termiosRestored:
              terminalModeWithoutPendin(sttyAfter) === terminalModeWithoutPendin(sttyBefore),
            restoreCountOk,
            abnormalCount,
            normalCount,
            pasteOffCount,
            variantSequenceOk,
          }).toEqual({
            ...meta,
            rcValid: true,
            termiosRestored: true,
            restoreCountOk: true,
            abnormalCount: pairedWithTerm ? abnormalCount : 1,
            normalCount: pairedWithTerm ? normalCount : 0,
            pasteOffCount: pairedWithTerm ? pasteOffCount : 1,
            variantSequenceOk: true,
          });
        } finally {
          if (fxPid !== null) tryKill(fxPid, "SIGKILL");
          await pty?.dispose();
          gateway.stop();
          cleanupIsolatedTestHome(root);
        }
      },
      30_000,
    );
  }
});
