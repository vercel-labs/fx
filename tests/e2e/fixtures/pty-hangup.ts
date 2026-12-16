
// Runs fx on a pseudo-terminal, waits for a line of output, then hangs the
// terminal up by closing its master, and reports how fx exited. Test helper
// only: it starts fx in its own session without a controlling terminal, as
// cli.test.ts does, so closing the master sends no SIGHUP.
//
// Each descriptor can go elsewhere: stdout can be a file the run returns, and
// stderr can be the terminal, or a terminal that is already hung up before fx
// starts, so a run shows which descriptor a command waits on.
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { constants, tmpdir } from "node:os";
import { basename, join } from "node:path";

// How long the helper waits for fx to show the needle, and then for fx to exit
// once its terminal closed, before it kills fx. They are the CLI hang-up
// driver's bounds (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts`
// NEEDLE_BOUND_S and CHILD_EXIT_BOUND_S): fx shows each needle here within
// about a second and exits within milliseconds of a hang-up, so only fx that
// never gets there or never ends reaches them, not a runner that stalls fx for
// a few seconds. With the longest hold a caller asks for, 1.5 s, they add up
// to 24.5 s, inside the callers' 30 s test timeouts, so a real hang fails in
// the caller's check with fx killed and its waits printed (FXC-3856).
const NEEDLE_BOUND_MS = 8_000;
const EXIT_BOUND_MS = 15_000;

const SCRIPT = [
  "import fcntl, json, os, pty, select, struct, subprocess, sys, termios, time",
  "cfg = json.loads(sys.argv[1])",
  "needle = cfg['needle'].encode('utf-8')",
  "master, slave = pty.openpty()",
  "fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))",
  "stdin_mode = cfg['stdin']",
  "stdout_mode = cfg['stdout']",
  "stderr_mode = cfg['stderr']",
  "closed_master = stderr_mode == 'closed' or stdin_mode == 'closed'",
  "pipe_r, pipe_w = os.pipe() if stdin_mode == 'pipe' else (None, None)",
  "if closed_master: os.close(master)",
  "def preexec():",
  "    os.setsid()",
  "    if stdin_mode == 'devnull':",
  "        fd = os.open('/dev/null', os.O_RDONLY)",
  "        os.dup2(fd, 0)",
  "        if fd > 2: os.close(fd)",
  "    elif stdin_mode == 'pipe':",
  "        os.dup2(pipe_r, 0)",
  "        os.close(pipe_w)",
  "    else:",
  "        os.dup2(slave, 0)",
  "    if stdout_mode == 'file':",
  "        out = os.open(cfg['stdoutPath'], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
  "        os.dup2(out, 1)",
  "        if out > 2: os.close(out)",
  "    else:",
  "        os.dup2(slave, 1)",
  "    if stderr_mode == 'file':",
  "        err = os.open(cfg['stderrPath'], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
  "        os.dup2(err, 2)",
  "        if err > 2: os.close(err)",
  "    else:",
  "        os.dup2(slave, 2)",
  "    if not closed_master: os.close(master)",
  "    if slave > 2: os.close(slave)",
  "    if pipe_r is not None and pipe_r > 2: os.close(pipe_r)",
  "proc = subprocess.Popen([cfg['fx']] + cfg['argv'], cwd=cfg['cwd'], preexec_fn=preexec, close_fds=False)",
  "os.close(slave)",
  "if pipe_r is not None: os.close(pipe_r)",
  "def read_chunk(seconds, buf):",
  "    r, _, _ = select.select([master], [], [], seconds)",
  "    if not r: return True",
  "    try:",
  "        data = os.read(master, 4096)",
  "    except OSError:",
  "        return False",
  "    buf.extend(data)",
  "    return bool(data)",
  "def file_text(path):",
  "    try:",
  "        return open(path, encoding='utf-8', errors='replace').read()",
  "    except OSError:",
  "        return ''",
  "buf = bytearray()",
  "seen = False",
  "needle_ms = None",
  "started_at = time.monotonic()",
  "deadline = started_at + cfg['timeoutMs'] / 1000",
  "while not closed_master and time.monotonic() < deadline and proc.poll() is None:",
  "    read_chunk(0.05, buf)",
  "    if needle in buf or cfg['needle'] in file_text(cfg['stderrPath']):",
  "        seen = True",
  "        needle_ms = round((time.monotonic() - started_at) * 1000)",
  "        break",
  "exited_while_live = False",
  "hold_until = time.monotonic() + cfg['holdMs'] / 1000",
  "while seen and not closed_master and time.monotonic() < hold_until:",
  "    if proc.poll() is not None:",
  "        exited_while_live = True",
  "        break",
  "    read_chunk(0.05, buf)",
  "ended_live = not closed_master and proc.poll() is not None",
  "if not closed_master: os.close(master)",
  "closed_at = time.monotonic()",
  "killed = False",
  "try:",
  "    rc = proc.wait(timeout=cfg['exitMs'] / 1000)",
  "except subprocess.TimeoutExpired:",
  "    proc.kill()",
  "    killed = True",
  "    rc = proc.wait()",
  "wait_ms = round((time.monotonic() - closed_at) * 1000)",
  "print(json.dumps({'status': rc, 'stderr': file_text(cfg['stderrPath']), 'stdout': file_text(cfg['stdoutPath']), 'terminalOutput': buf.decode('utf-8', 'replace'), 'needleSeen': seen, 'exitedWhileLive': exited_while_live, 'killed': killed, 'needleMs': needle_ms, 'waitMs': wait_ms, 'endedLive': ended_live}))",
].join("\n");

export type HangupRun = {
  status: number | null;
  /** fx's stderr when it went to a file. */
  stderr: string;
  /** fx's stdout when it went to a file. */
  stdout: string;
  /** Everything read back from the terminal, when stdout or stderr was on it. */
  terminalOutput: string;
  needleSeen: boolean;
  exitedWhileLive: boolean;
  killed: boolean;
};

/** What the helper prints: the run, and the waits that it logs. */
type HelperResult = HangupRun & { needleMs: number | null; waitMs: number; endedLive: boolean };

// Only the helper knows when it killed fx, so a signal from elsewhere is never
// named as its kill.
function endNote(run: HangupRun, exitMs: number): string {
  if (run.killed) return `, killed: no exit within ${exitMs / 1000} s`;
  const status = run.status;
  if (status === null || status >= 0) return "";
  const name = Object.entries(constants.signals).find(([, number]) => number === -status)?.[0] ?? "unknown";
  return `, ended by signal ${-status} (${name}), which the helper did not send`;
}

export async function runUntilTerminalHangsUp(opts: {
  fxBin: string;
  argv: string[];
  cwd: string;
  env: Record<string, string | undefined>;
  needle: string;
  /** stdin is the terminal (default `pty`), or a terminal that hung up before fx started (`closed`). */
  stdin: "pty" | "devnull" | "pipe" | "closed";
  /** stdout goes to the terminal (default) or to a file that the run returns. */
  stdout?: "pty" | "file";
  /** stderr goes to a file (default), to the terminal, or to a terminal that hung up before fx started. */
  stderr?: "file" | "pty" | "closed";
  /** How long fx must keep running on the live terminal after the needle appears. */
  holdMs?: number;
  timeoutMs?: number;
  exitMs?: number;
}): Promise<HangupRun> {
  const startedAt = performance.now();
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-pty-hangup-")));
  try {
    const env: Record<string, string> = {};
    for (const [key, value] of Object.entries(opts.env)) if (value !== undefined) env[key] = value;
    const config = {
      fx: opts.fxBin,
      argv: opts.argv,
      cwd: opts.cwd,
      stdout: opts.stdout ?? "pty",
      stdoutPath: join(root, "stdout.log"),
      stderr: opts.stderr ?? "file",
      stderrPath: join(root, "stderr.log"),
      needle: opts.needle,
      stdin: opts.stdin,
      holdMs: opts.holdMs ?? 0,
      timeoutMs: opts.timeoutMs ?? NEEDLE_BOUND_MS,
      exitMs: opts.exitMs ?? EXIT_BOUND_MS,
    };
    const proc = Bun.spawn(["python3", "-c", SCRIPT, JSON.stringify(config)], {
      cwd: opts.cwd,
      env,
      stdout: "pipe",
      stderr: "pipe",
    });
    const [out, err, code] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
      proc.exited,
    ]);
    if (code !== 0) throw new Error(`pty helper exited ${code}: ${err}`);
    const { needleMs, waitMs, endedLive, ...run } = JSON.parse(out.trim().split("\n").at(-1) ?? "") as HelperResult;
    const command = [basename(opts.fxBin), ...opts.argv].join(" ");
    const closedFirst = opts.stdin === "closed" || opts.stderr === "closed";
    const needle = JSON.stringify(opts.needle);
    if (needleMs !== null) console.log(`pty-hangup: ${command} showed ${needle} after ${needleMs} ms`);
    else if (!closedFirst) console.log(`pty-hangup: ${command} did not show ${needle} ${endedLive ? "before it ended" : `within ${config.timeoutMs / 1000} s`}`);
    const when = closedFirst
      ? `${waitMs} ms after it started on a terminal that had hung up`
      : endedLive
        ? "before its terminal closed"
        : `${waitMs} ms after its terminal closed`;
    console.log(`pty-hangup: ${command} ended ${run.status} ${when}, ${Math.round(performance.now() - startedAt)} ms in all${endNote(run, config.exitMs)}`);
    return run;
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}
