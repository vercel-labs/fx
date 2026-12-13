// Spec-to-code driver for tests/tla/cli_hangup/CliHangup.tla (design-a.cfg).
//
// Runs TLC to dump the reachable state graph of design-a.cfg, drives real
// CLI commands (`fx ask`, `fx replay`, `fx status`, `fx login`, `fx teams`, `fx slack install`)
// through non-controlling PTYs (`os.setsid()` without TIOCSCTTY so SIGHUP is
// not delivered) and fake servers, and checks that every state key in TLC's
// graph is either observed by a run or explicitly listed in UNREACHED_STATES.
import { describe, expect, spyOn, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { constants, tmpdir } from "node:os";
import { basename, join } from "node:path";
import { parseValue } from "../graph.mjs";
import { binary, targetHelpers, targetModule, testEnvironment } from "../lib/context";
import { TLA_ROOT, outDir, runTlc } from "../lib/tlc";

const { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewaySse, startDynamicFakeGateway } = await targetHelpers();
const { startFakeIssuer } = await targetModule("fx-login-fakes.ts");
const { fxLoginStoreSnapshot, signInKeyedFxLogin, storedKeyedFxLogin } = await targetModule("fx-login-store.ts");
const PYTHON = Bun.which("python3");

type ModelState = {
  termState: string;
  phase: string;
  errKind: string;
  errOnOpenTerm: boolean;
  hasCatch: boolean;
  outcome: string;
  msgPrinted: string;
};

const stateKey = (s: ModelState): string =>
  `${s.termState}|${s.phase}|${s.errKind}|openErr=${s.errOnOpenTerm}|catch=${s.hasCatch}|${s.outcome}|${s.msgPrinted}`;

// States in design-a.cfg that an external black-box fx process cannot trigger
// or pause inside, each paired with its concrete reason and pinning unit test.
const UNREACHED_STATES: Record<string, string> = {
  "open|subcmd_catch|eio_tty|openErr=true|catch=true|running|none": "open-tty EIO cannot be forced from outside; pinned by cli_surface.zig/cli_ask.zig unit tests",
  "open|exit_handler|eio_tty|openErr=true|catch=false|running|none": "open-tty EIO cannot be forced from outside; pinned by cli_surface.zig/cli_replay.zig/cli_ask.zig unit tests",
  "open|done|eio_tty|openErr=true|catch=false|error_1|disk": "open-tty EIO cannot be forced from outside; pinned by cli_replay.zig/ask_presentation.zig unit tests",
  "open|done|eio_tty|openErr=true|catch=true|error_1|swallowed": "open-tty EIO cannot be forced from outside; pinned by cli_surface.zig unit tests",
  "hung_up|subcmd_catch|eio_tty|openErr=true|catch=true|running|none": "open-tty EIO before hang-up is transient; pinned by unit tests",
  "hung_up|exit_handler|eio_tty|openErr=true|catch=false|running|none": "open-tty EIO before hang-up is transient; pinned by unit tests",
  "hung_up|done|eio_tty|openErr=true|catch=false|error_1|disk": "open-tty EIO before hang-up cannot be timed externally; pinned by unit tests",
  "hung_up|done|eio_tty|openErr=true|catch=true|error_1|swallowed": "open-tty EIO before hang-up cannot be timed externally; pinned by unit tests",
  "hung_up|exit_handler|eio_file|openErr=false|catch=false|running|none": "simultaneous file error and tty hang-up in one command; file errors stay independent of terminalGone",
  "hung_up|exit_handler|eio_file|openErr=false|catch=true|running|none": "simultaneous file error and tty hang-up in one command; file errors stay independent of terminalGone",
  "hung_up|exit_handler|eio_file|openErr=true|catch=false|running|none": "simultaneous file error and tty hang-up in one command; file errors stay independent of terminalGone",
  "hung_up|exit_handler|eio_file|openErr=true|catch=true|running|none": "simultaneous file error and tty hang-up in one command; file errors stay independent of terminalGone",
  "hung_up|done|eio_file|openErr=false|catch=false|error_1|file_err": "simultaneous file error and tty hang-up; pinned by terminalGone(file)==false unit tests",
  "hung_up|done|eio_file|openErr=false|catch=true|error_1|file_err": "simultaneous file error and tty hang-up; pinned by terminalGone(file)==false unit tests",
  "hung_up|done|eio_file|openErr=true|catch=false|error_1|file_err": "simultaneous file error and tty hang-up; pinned by terminalGone(file)==false unit tests",
  "hung_up|done|eio_file|openErr=true|catch=true|error_1|file_err": "simultaneous file error and tty hang-up; pinned by terminalGone(file)==false unit tests",
  "open|exit_handler|eio_file|openErr=true|catch=false|running|none": "transient internal frame inside command exit",
  "open|exit_handler|eio_file|openErr=true|catch=true|running|none": "transient internal frame inside command exit",
  "hung_up|exit_handler|TerminalHungUp|openErr=false|catch=false|running|none": "transient internal frame inside commandFailure",
  "hung_up|exit_handler|TerminalHungUp|openErr=false|catch=true|running|none": "transient internal frame inside commandFailure",
  "hung_up|write_io|none|openErr=false|catch=false|running|none": "transient internal window between pty close and next write",
  "hung_up|write_io|none|openErr=false|catch=true|running|none": "transient internal window between pty close and next write",
  "hung_up|stdin_prompt|none|openErr=false|catch=false|running|none": "transient internal window between pty close and next read",
  "hung_up|stdin_prompt|none|openErr=false|catch=true|running|none": "transient internal window between pty close and next read",
};

// How long the driver waits for fx to exit once it closed fx's terminal,
// before it kills fx. fx sees a hang-up within one poll of 100 ms or less,
// and its commands here exit at most about 120 ms after it, also on a fully
// loaded machine, so only fx that never ends reaches this. A runner that
// stalls fx for a few seconds must not, as the old 3 s did (FXC-3792). It
// keeps each test, with its other work, inside its test timeout, so a real
// hang fails here with fx killed and its wait printed.
const CHILD_EXIT_BOUND_S = 15;

// How long the driver reads fx on its live terminal: until fx shows a case's
// needle, on its terminal or in its stderr file, or in `open` mode until fx
// ends. fx shows each needle here within about a second, so only fx that never
// reaches the state the case hangs up in reaches this, and the case then fails
// with fx killed.
const NEEDLE_BOUND_S = 8;

const PTY_DRIVER = [
  "import fcntl, json, os, pty, select, signal, struct, subprocess, sys, termios, time",
  "mode, fx_bin, cwd, stderr_path, needle_s, input_s, end_file, *argv = sys.argv[1:]",
  "needle = needle_s.encode('latin1')",
  "master, slave = pty.openpty()",
  "fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))",
  "err_master = err_slave = None",
  "if mode == 'separate_err':",
  "    err_master, err_slave = pty.openpty()",
  "def preexec():",
  "    os.setsid()",
  "    if mode in ('immediate_null_in', 'immediate_hung_out', 'immediate_file_out'):",
  "        null_in = os.open('/dev/null', os.O_RDONLY)",
  "        os.dup2(null_in, 0)",
  "        os.close(null_in)",
  "    elif mode == 'immediate_closed_pipe_in':",
  "        pipe_r, pipe_w = os.pipe()",
  "        os.close(pipe_w)",
  "        os.dup2(pipe_r, 0)",
  "        os.close(pipe_r)",
  "    else:",
  "        os.dup2(slave, 0)",
  "    file_stdout = mode in ('immediate_hung_in', 'immediate_closed_pipe_in', 'immediate_file_out')",
  "    os.dup2(os.open(stderr_path + '.stdout', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600) if file_stdout else slave, 1)",
  "    if err_slave is not None:",
  "        os.dup2(err_slave, 2)",
  "    else:",
  "        err_fd = os.open(stderr_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
  "        os.dup2(slave if mode == 'immediate_hung_err' else err_fd, 2)",
  "        if err_fd > 2: os.close(err_fd)",
  "    if slave > 2: os.close(slave)",
  "    if not mode.startswith('immediate'): os.close(master)",
  "    if err_slave is not None and err_slave > 2: os.close(err_slave)",
  "    if err_master is not None: os.close(err_master)",
  "if mode.startswith('immediate'):",
  "    os.close(master)",
  "proc = subprocess.Popen([fx_bin] + argv, cwd=cwd, preexec_fn=preexec, close_fds=False)",
  "os.close(slave)",
  "if err_slave is not None: os.close(err_slave)",
  "def drain(fd):",
  "    chunks = []",
  "    while True:",
  "        r, _, _ = select.select([fd], [], [], 0.05)",
  "        if not r: break",
  "        try:",
  "            d = os.read(fd, 4096)",
  "            if not d: break",
  "            chunks.append(d)",
  "        except OSError: break",
  "    return b''.join(chunks)",
  "needle_ms = needle_in = None",
  "needle_missing = needle_timed_out = False",
  "if mode.startswith('immediate'):",
  "    pass",
  "elif mode == 'open':",
  "    buf = bytearray()",
  "    sent_input = False",
  `    deadline = time.monotonic() + ${NEEDLE_BOUND_S}`,
  "    while proc.poll() is None and time.monotonic() < deadline:",
  "        r, _, _ = select.select([master], [], [], 0.05)",
  "        if r:",
  "            try: chunk = os.read(master, 4096)",
  "            except OSError: break",
  "            if not chunk: break",
  "            buf.extend(chunk)",
  "            if input_s and not sent_input and needle in buf:",
  "                sent_input = True",
  "                os.write(master, input_s.encode('latin1'))",
  "    buf.extend(drain(master))",
  "    os.close(master)",
  "else:",
  "    watch_fd = err_master if err_master is not None else master",
  "    # Here fx's stderr goes to a file unless it has a terminal of its own, so a needle fx writes there is read from that file.",
  "    err_file = open(stderr_path, 'rb') if err_master is None else None",
  "    buf = bytearray()",
  "    err_buf = bytearray()",
  "    sent_11 = False",
  "    sent_6n = False",
  "    started_at = time.monotonic()",
  `    deadline = started_at + ${NEEDLE_BOUND_S}`,
  "    while time.monotonic() < deadline:",
  "        r, _, _ = select.select([watch_fd], [], [], 0.1)",
  "        ended = False",
  "        if r:",
  "            try: chunk = os.read(watch_fd, 4096)",
  "            except OSError: chunk = b''",
  "            if chunk:",
  "                buf.extend(chunk)",
  "                if mode == 'ask_stream':",
  "                    if not sent_11 and b'\\x1b]11;?' in buf:",
  "                        sent_11 = True",
  "                        os.write(master, b'\\x1b]11;rgb:0000/0000/0000\\x1b\\\\\\x1b[?1;2c')",
  "                    if not sent_6n and b'\\x1b[6n' in buf:",
  "                        sent_6n = True",
  "                        os.write(master, b'\\x1b[1;1R')",
  "            else: ended = True",
  "        if err_file is not None: err_buf.extend(err_file.read())",
  "        if needle:",
  "            needle_in = 'on its terminal' if needle in buf else 'in its stderr file' if needle in err_buf else None",
  "            if needle_in:",
  "                needle_ms = round((time.monotonic() - started_at) * 1000)",
  "                break",
  "        elif len(buf) > 0:",
  "            break",
  "        if ended: break",
  "    else:",
  "        needle_timed_out = bool(needle)",
  "    # Every way out of the wait closes the terminal, so fx that waits on it sees the hang-up.",
  "    os.close(master)",
  "    if needle_in and mode in ('ask_stream', 'wait_needle'):",
  "        sys.stdout.write('PTY_CLOSED\\n')",
  "        sys.stdout.flush()",
  "    if err_file is not None: err_file.close()",
  "    needle_missing = bool(needle) and needle_ms is None",
  "closed_at = time.monotonic()",
  "ended_at_file = False",
  "if end_file:",
  "    # fx keeps running in such a case, so it is ended once the file that shows the case's check exists.",
  `    end_by = closed_at + ${CHILD_EXIT_BOUND_S}`,
  "    while proc.poll() is None and not os.path.exists(end_file) and time.monotonic() < end_by:",
  "        time.sleep(0.05)",
  "    ended_at_file = proc.poll() is None and os.path.exists(end_file)",
  "# fx that never showed its needle by the bound has failed the case already, and fx that",
  "# keeps running has been waited for already: either is killed at once.",
  "killed = False",
  `try: rc = proc.wait(timeout=0 if needle_timed_out or end_file else ${CHILD_EXIT_BOUND_S})`,
  "except subprocess.TimeoutExpired:",
  "    killed = True",
  "    try: os.killpg(proc.pid, signal.SIGKILL)",
  "    except (ProcessLookupError, PermissionError):",
  "        try: proc.kill()",
  "        except ProcessLookupError: pass",
  "    rc = proc.wait(timeout=2.0)",
  "wait_ms = round((time.monotonic() - closed_at) * 1000)",
  "if err_master is not None:",
  "    stderr_txt = drain(err_master).decode('utf-8', 'replace')",
  "    os.close(err_master)",
  "else:",
  "    stderr_txt = open(stderr_path, encoding='utf-8', errors='replace').read()",
  "print(json.dumps({'status': rc, 'stderr': stderr_txt, 'wait_ms': wait_ms, 'needle_ms': needle_ms, 'needle_in': needle_in, 'needle_missing': needle_missing, 'needle_timed_out': needle_timed_out, 'ended_at_file': ended_at_file, 'killed': killed}))",
].join("\n");

async function loadGraphKeys(): Promise<Set<string>> {
  const dir = outDir("cli-hangup-driver-graph");
  const run = await runTlc(
    dir,
    "CliHangup",
    "design-a.cfg",
    ["CliHangup.tla", "design-a.cfg"],
    join(TLA_ROOT, "cli_hangup"),
    ["-dump", "dot,actionlabels", "graph"],
  );
  if (run.exitCode !== 0) {
    throw new Error(`TLC failed on CliHangup design-a.cfg (exit ${run.exitCode}):\n${run.output}`);
  }
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, ch) => (ch === "n" ? "\n" : ch));
  const keys = new Set<string>();
  for (const line of dot.split("\n")) {
    const m = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"(.*)$/.exec(line);
    if (!m) continue;
    const raw: Record<string, any> = {};
    for (const entry of unescape(m[2]!).split(/\n(?=\/\\ )/)) {
      const kv = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (kv) raw[kv[1]!] = parseValue(kv[2]!.trim());
    }
    keys.add(stateKey(raw as ModelState));
  }
  expect(keys.size).toBeGreaterThan(0);
  return keys;
}

// What ended a command, for its log line. Only the helper knows when it killed
// the command, so a signal from elsewhere, such as the command's own SIGKILL,
// is never named as the driver's kill (FXC-3856).
function endNote(status: number, killed: boolean, endedAtFile: boolean, waitedForFile: boolean): string {
  if (endedAtFile) return ", ended by the driver once its check's file existed";
  if (killed && waitedForFile) return `, killed: its check's file did not appear within ${CHILD_EXIT_BOUND_S} s`;
  if (killed) return `, killed: no exit within ${CHILD_EXIT_BOUND_S} s`;
  if (status < 0) {
    const name = Object.entries(constants.signals).find(([, number]) => number === -status)?.[0] ?? "unknown";
    return `, ended by signal ${-status} (${name}), which the driver did not send`;
  }
  return "";
}

async function runPty(opts: {
  mode:
    | "immediate"
    | "immediate_null_in"
    | "immediate_hung_err"
    | "immediate_hung_in"
    | "immediate_hung_out"
    | "immediate_closed_pipe_in"
    | "immediate_file_out"
    | "open"
    | "ask_stream"
    | "wait_needle"
    | "separate_err";
  argv: string[];
  cwd: string;
  env: Record<string, string>;
  needle?: string;
  input?: string;
  onPtyClosed?: () => void;
  captureStdout?: boolean;
  /** For fx that keeps running in the case: the file that shows the case's check, such as a browser launch. fx is ended once it exists. */
  endWhenFile?: string;
  /** A planted program to run in fx's place, for the driver's own tests. */
  bin?: string;
}): Promise<{ status: number; stderr: string; stdout?: string }> {
  const startedAt = performance.now();
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-cli-hangup-")));
  const stderrPath = join(root, "stderr.log");
  const proc = Bun.spawn(
    ["python3", "-c", PTY_DRIVER, opts.mode, opts.bin ?? binary, opts.cwd, stderrPath, opts.needle ?? "", opts.input ?? "", opts.endWhenFile ?? "", ...opts.argv],
    { cwd: opts.cwd, env: testEnvironment(opts.env), stdout: "pipe", stderr: "pipe" },
  );
  const lines: string[] = [];
  const reader = proc.stdout.getReader();
  const decoder = new TextDecoder();
  let buf = "";
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (line === "PTY_CLOSED") opts.onPtyClosed?.();
        else if (line) lines.push(line);
      }
    }
    if (buf.trim()) lines.push(buf.trim());
    const exitCode = await proc.exited;
    const helperErr = await new Response(proc.stderr).text();
    if (exitCode !== 0) throw new Error(`pty driver failed (${exitCode}): ${helperErr}`);
    const {
      wait_ms: waitMs,
      needle_ms: needleMs,
      needle_in: needleIn,
      needle_missing: needleMissing,
      needle_timed_out: needleTimedOut,
      ended_at_file: endedAtFile,
      killed,
      ...observed
    } = JSON.parse(lines[lines.length - 1]!);
    const command = `${[opts.bin ? basename(opts.bin) : "fx", ...opts.argv].join(" ")} (${opts.mode})`;
    if (needleMs !== null) console.log(`cli_hangup: ${command} showed ${JSON.stringify(opts.needle)} ${needleIn} after ${needleMs} ms`);
    if (needleMissing) {
      const why = needleTimedOut ? `within ${NEEDLE_BOUND_S} s, and was killed` : `before it ended ${observed.status}`;
      throw new Error(
        `${command} never showed ${JSON.stringify(opts.needle)} on its terminal or in its stderr file ${why}, ` +
          `so it never reached the state this case hangs up in. Its stderr: ${JSON.stringify(observed.stderr.slice(-400))}`,
      );
    }
    const totalMs = Math.round(performance.now() - startedAt);
    const why = endNote(observed.status, killed, endedAtFile, Boolean(opts.endWhenFile));
    console.log(`cli_hangup: ${command} ended ${observed.status} ${waitMs} ms after its terminal closed, ${totalMs} ms in all${why}`);
    if (opts.captureStdout) observed.stdout = existsSync(`${stderrPath}.stdout`) ? readFileSync(`${stderrPath}.stdout`, "utf8") : "";
    return observed;
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

function writeSampleTape(path: string) {
  const magic = Buffer.from("FXTP\x01", "latin1");
  const ver = Buffer.from("0.0.1", "latin1");
  const line = Buffer.from("CLI_HANGUP_DRIVER_" + "X".repeat(80) + "\r\n", "latin1");
  const header = Buffer.alloc(13);
  header.writeUInt16LE(80, 0);
  header.writeUInt16LE(24, 2);
  header.writeBigInt64LE(123456789n, 4);
  header.writeUInt8(ver.length, 12);
  const frameHeader = Buffer.alloc(9);
  frameHeader.writeInt32LE(1, 0);
  frameHeader.writeUInt8(1, 4);
  frameHeader.writeUInt32LE(line.length, 5);
  const frames = Buffer.concat(Array.from({ length: 1200 }, () => Buffer.concat([frameHeader, line])));
  writeFileSync(path, Buffer.concat([magic, header, ver, frames]));
}

/// Saves an fx login for `teamId` in the login store, as a sign-in in a new
/// fx does, and makes it the last key, so `fx teams` starts from it with no
/// old record to move.
function writeKeyedLogin(home: string, teamId: string, issuer: string) {
  signInKeyedFxLogin(home, {
    issuer,
    client_id: "test-client",
    access_token: "seeded-token",
    refresh_token: "seeded-refresh",
    expires_at_ms: Date.now() + 3600_000,
    scope: "openid",
    token_type: "Bearer",
    team_id: teamId,
    team_slug: "team-old",
  });
}

describe.skipIf(!PYTHON)("CliHangup spec-to-code driver", () => {
  test("drives real CLI commands along CliHangup design-a.cfg", async () => {
    const graphKeys = await loadGraphKeys();
    const covered = new Set<string>();
    const mark = (s: ModelState) => covered.add(stateKey(s));

    // 1. Open-terminal write_io -> ok_0 (catch=false) + missing file errors (catch=false & catch=true).
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-open-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      try {
        mark({ termState: "open", phase: "write_io", errKind: "none", errOnOpenTerm: false, hasCatch: false, outcome: "running", msgPrinted: "none" });
        const statusOpen = await runPty({ mode: "open", argv: ["status"], cwd: root, env: { HOME: home } });
        expect(statusOpen).toEqual({ status: 0, stderr: "" });
        mark({ termState: "open", phase: "done", errKind: "none", errOnOpenTerm: false, hasCatch: false, outcome: "ok_0", msgPrinted: "none" });

        const missingText = await runPty({
          mode: "open",
          argv: ["replay", join(root, "missing.fxtape")],
          cwd: root,
          env: { HOME: home },
        });
        expect(missingText.status).toBe(1);
        expect(missingText.stderr).toContain("cannot open");
        mark({ termState: "open", phase: "done", errKind: "eio_file", errOnOpenTerm: true, hasCatch: false, outcome: "error_1", msgPrinted: "file_err" });

        mark({ termState: "open", phase: "write_io", errKind: "none", errOnOpenTerm: false, hasCatch: true, outcome: "running", msgPrinted: "none" });
        const missingJson = await runPty({
          mode: "open",
          argv: ["replay", join(root, "missing.fxtape"), "--json"],
          cwd: root,
          env: { HOME: home },
        });
        expect(missingJson.status).toBe(1);
        mark({ termState: "open", phase: "done", errKind: "eio_file", errOnOpenTerm: true, hasCatch: true, outcome: "error_1", msgPrinted: "file_err" });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 2. Open-terminal stdin_prompt -> ok_0 (catch=true) & hung_up stdin_prompt -> quiet_129 (catch=true).
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-teams-")));
      const home = join(root, "home");
      const gateway = startDynamicFakeGateway(() => Response.json({ data: [] }));
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          if (new URL(request.url).pathname === "/v2/teams") {
            return Response.json({
              teams: [
                { id: "team_one", slug: "team-one", name: "Team One" },
                { id: "team_two", slug: "team-two", name: "Team Two" },
              ],
            });
          }
          return new Response("not found", { status: 404 });
        },
      });
      try {
        writeKeyedLogin(home, "team_old", `http://127.0.0.1:${issuer.port}`);
        mark({ termState: "open", phase: "stdin_prompt", errKind: "none", errOnOpenTerm: false, hasCatch: true, outcome: "running", msgPrinted: "none" });
        const openTeams = await runPty({
          mode: "open",
          argv: ["teams"],
          cwd: root,
          needle: "Select a Vercel team",
          input: "2",
          env: {
            HOME: home,
            FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${issuer.port}`,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
          },
        });
        expect(openTeams).toEqual({ status: 0, stderr: "" });
        // The pick is the last key now, on the same login: no new token.
        expect(storedKeyedFxLogin(home)).toMatchObject({ team_id: "team_two", access_token: "seeded-token" });
        // The team it left keeps its own entry.
        expect(storedKeyedFxLogin(home, "team_old")?.team_id).toBe("team_old");
        mark({ termState: "open", phase: "done", errKind: "none", errOnOpenTerm: false, hasCatch: true, outcome: "ok_0", msgPrinted: "none" });

        writeKeyedLogin(home, "team_old", `http://127.0.0.1:${issuer.port}`);
        const before = fxLoginStoreSnapshot(home);
        const closedTeams = await runPty({
          mode: "wait_needle",
          argv: ["teams"],
          cwd: root,
          needle: "Select a Vercel team",
          env: {
            HOME: home,
            FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${issuer.port}`,
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
          },
        });
        expect(closedTeams).toEqual({ status: 129, stderr: "" });
        // The hung-up pick saved nothing: every stored login file is as it was.
        expect(fxLoginStoreSnapshot(home)).toEqual(before);
        expect(storedKeyedFxLogin(home)?.team_id).toBe("team_old");
        mark({ termState: "hung_up", phase: "subcmd_catch", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: true, outcome: "running", msgPrinted: "none" });
        mark({ termState: "hung_up", phase: "done", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: true, outcome: "quiet_129", msgPrinted: "none" });
      } finally {
        issuer.stop(true);
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 3. Open -> hung_up stdin_prompt (catch=false) via fx login grok.
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-grok-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const grokIssuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          return Response.json({
            authorization_endpoint: `http://127.0.0.1:${grokIssuer.port}/authorize`,
            token_endpoint: `http://127.0.0.1:${grokIssuer.port}/token`,
          });
        },
      });
      try {
        mark({ termState: "open", phase: "stdin_prompt", errKind: "none", errOnOpenTerm: false, hasCatch: false, outcome: "running", msgPrinted: "none" });
        const closedGrok = await runPty({
          mode: "wait_needle",
          argv: ["login", "grok"],
          cwd: root,
          needle: "Paste the code",
          env: {
            HOME: home,
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_GROK_ISSUER_URL: `http://127.0.0.1:${grokIssuer.port}`,
          },
        });
        expect(closedGrok).toEqual({ status: 129, stderr: "" });
        mark({ termState: "hung_up", phase: "done", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: false, outcome: "quiet_129", msgPrinted: "none" });
      } finally {
        grokIssuer.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 3c. Open -> hung_up stdin_prompt (catch=false) via fx slack install: the
    // browser wait ends quietly (FXC-2568). Its progress lines reach stderr, a file
    // here, before the wait, so the driver reads the needle from that file, and this
    // case pins only the exit; slack-install.test.ts pins the lines.
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-slack-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const slackConfig = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          if (new URL(request.url).pathname !== "/api/slack/install/config") return new Response("Not found", { status: 404 });
          return Response.json({ client_id: "123.456", app_id: "AFX", team_id: "TVERCEL", scope: "app_mentions:read", redirect_uri: "https://fx.sh/api/slack/oauth/callback" });
        },
      });
      try {
        mark({ termState: "open", phase: "stdin_prompt", errKind: "none", errOnOpenTerm: false, hasCatch: false, outcome: "running", msgPrinted: "none" });
        const closedSlack = await runPty({
          mode: "wait_needle",
          argv: ["slack", "install"],
          cwd: root,
          needle: "Open on this computer",
          env: {
            HOME: home,
            FX_SOUND: "0",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_SLACK_ORIGIN: `http://127.0.0.1:${slackConfig.port}`,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_TEST_SKIP_ONBOARDING: "1",
          },
        });
        expect(closedSlack.status).toBe(129);
        mark({ termState: "hung_up", phase: "done", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: false, outcome: "quiet_129", msgPrinted: "none" });
      } finally {
        slackConfig.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 3d. fx slack install with stdin, stdout and stderr on a terminal that hung up
    // before it started, in text and --json modes: its first progress write finds the
    // terminal gone, so it exits 129 quietly (FXC-2595). The config comes from a local
    // server, as in 3c.
    for (const argv of [["slack", "install"], ["slack", "install", "--json"]]) {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-slack-closed-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const slackConfig = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          if (new URL(request.url).pathname !== "/api/slack/install/config") return new Response("Not found", { status: 404 });
          return Response.json({ client_id: "123.456", app_id: "AFX", team_id: "TVERCEL", scope: "app_mentions:read", redirect_uri: "https://fx.sh/api/slack/oauth/callback" });
        },
      });
      try {
        const closedSlackStart = await runPty({
          mode: "immediate_hung_err",
          argv,
          cwd: root,
          env: {
            HOME: home,
            FX_SOUND: "0",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_SLACK_ORIGIN: `http://127.0.0.1:${slackConfig.port}`,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_TEST_SKIP_ONBOARDING: "1",
          },
        });
        expect(closedSlackStart).toEqual({ status: 129, stderr: "" });
      } finally {
        slackConfig.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 3b. A bare fx login on a terminal that hung up before it started ends
    // quietly before its provider question, without starting the Vercel sign-in.
    // Linux reports such a pty as not a terminal, which must not read as a pipe.
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-login-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const issuerRequests: string[] = [];
      const vercelIssuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          issuerRequests.push(`${request.method} ${new URL(request.url).pathname}`);
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const closedLogin = await runPty({
          mode: "immediate",
          argv: ["login"],
          cwd: root,
          env: {
            HOME: home,
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${vercelIssuer.port}`,
          },
        });
        expect(closedLogin).toEqual({ status: 129, stderr: "" });
        expect(issuerRequests).toEqual([]);

        // Input from /dev/null with output on the hung-up pty: the hang-up wins
        // over the input not being a terminal.
        const closedOutLogin = await runPty({
          mode: "immediate_null_in",
          argv: ["login"],
          cwd: root,
          env: {
            HOME: home,
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${vercelIssuer.port}`,
          },
        });
        expect(closedOutLogin).toEqual({ status: 129, stderr: "" });
        expect(issuerRequests).toEqual([]);

        // Pasting a key needs the terminal too: one that hung up ends the
        // command quietly instead of saying a terminal is required. The
        // Gemini paste checks the terminal first; the AI Gateway paste stops
        // earlier here, because the driver turns off stored keys.
        const closedPaste = await runPty({
          mode: "immediate",
          argv: ["login", "google", "--api-key"],
          cwd: root,
          env: { HOME: home },
        });
        expect(closedPaste).toEqual({ status: 129, stderr: "" });
        mark({ termState: "hung_up", phase: "done", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: false, outcome: "quiet_129", msgPrinted: "none" });
      } finally {
        vercelIssuer.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 3c. A bare fx ask with no prompt on a terminal that hung up ends quietly.
    // macOS still calls such a pty a terminal, so the missing-prompt usage error
    // (exit 2) must give way to the hang-up (exit 129).
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-ask-")));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      try {
        const closedAsk = await runPty({ mode: "immediate", argv: ["ask"], cwd: root, env: { HOME: home } });
        expect(closedAsk).toEqual({ status: 129, stderr: "" });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 3d. fx mod on a terminal that hung up before it started: its listing (output) and its install question (input) end quietly with 129.
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-mods-")));
      const home = join(root, "home");
      const installedSource = join(root, "glm");
      const newSource = join(root, "plain");
      mkdirSync(join(home, ".fx"), { recursive: true });
      // Mods ship dark; this profile turns them on (`src/core/config/experiments.zig`).
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { mods: true } }));
      mkdirSync(installedSource, { recursive: true });
      mkdirSync(newSource, { recursive: true });
      writeFileSync(join(installedSource, "mod.json"), JSON.stringify({ name: "glm", version: "1.0.0", description: "Coding plan" }));
      writeFileSync(join(newSource, "mod.json"), JSON.stringify({ name: "plain", version: "1.0.0", description: "Plain" }));
      try {
        // A listing needs an installed mod, so the output has text to write to the hung-up terminal.
        const installed = Bun.spawnSync([binary, "mod", "add", "--yes", installedSource], { cwd: root, env: testEnvironment({ HOME: home }), stdout: "pipe", stderr: "pipe" });
        expect(installed.exitCode).toBe(0);
        expect(await runPty({ mode: "immediate", argv: ["mod", "list"], cwd: root, env: { HOME: home } })).toEqual({ status: 129, stderr: "" });
        // A listing longer than the 1 KiB output buffer fails mid-write: the failed write must not add an error message on stderr.
        const servers = Object.fromEntries(Array.from({ length: 40 }, (_, i) => [`server-${String(i).padStart(2, "0")}`, { command: "/bin/false" }]));
        writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcpServers: servers }));
        expect(await runPty({ mode: "immediate", argv: ["mcp", "list"], cwd: root, env: { HOME: home } })).toEqual({ status: 129, stderr: "" });
        mark({ termState: "hung_up", phase: "done", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: true, outcome: "quiet_129", msgPrinted: "none" });

        const closedAdd = await runPty({ mode: "immediate", argv: ["mod", "add", newSource], cwd: root, env: { HOME: home } });
        expect(closedAdd).toEqual({ status: 129, stderr: "" });
        // With stderr on the same hung-up terminal, a `--yes` install must end before it installs anything.
        const closedYesAdd = await runPty({ mode: "immediate_hung_err", argv: ["mod", "add", "--yes", newSource], cwd: root, env: { HOME: home } });
        expect(closedYesAdd).toEqual({ status: 129, stderr: "" });
        expect(existsSync(join(home, ".fx", "mods", "plain"))).toBe(false);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }

    // 4. Write-side hang-ups (catch=false: fx status, fx replay, fx ask mid-stream; catch=true: fx login --api-key).
    {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-write-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(join(workspace, "note.txt"), "hello\n");
      const tapePath = join(root, "sample.fxtape");
      writeSampleTape(tapePath);

      let releaseTurn2!: () => void;
      const turn2Gate = new Promise<void>((resolve) => {
        releaseTurn2 = resolve;
      });
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes("drv_call_1")) {
          return fakeGatewaySse([
            { type: "text-delta", id: "answer_1", delta: "First chunk paragraph." },
            { type: "tool-call", toolCallId: "drv_call_1", toolName: "read_file", input: { path: "note.txt" } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 2 }, outputTokens: { total: 10 } } },
          ]);
        }
        await turn2Gate;
        return fakeGatewayFinalText("Second chunk after hangup.");
      });
      try {
        expect(await runPty({ mode: "immediate", argv: ["status"], cwd: workspace, env: { HOME: home } })).toEqual({ status: 129, stderr: "" });
        expect(await runPty({ mode: "wait_needle", argv: ["replay", tapePath, "--frames"], cwd: workspace, env: { HOME: home } })).toEqual({ status: 129, stderr: "" });

        const askMid = await runPty({
          mode: "ask_stream",
          argv: ["ask", "--auto", "Read note.txt and reply."],
          cwd: workspace,
          // The last word of the first step: fx paints a streamed line in
          // parts, so the whole line never shows in one write.
          needle: "paragraph.",
          onPtyClosed: () => releaseTurn2(),
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "drv-key",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          },
        });
        expect(askMid).toEqual({ status: 129, stderr: "" });
        mark({ termState: "hung_up", phase: "done", errKind: "TerminalHungUp", errOnOpenTerm: false, hasCatch: false, outcome: "quiet_129", msgPrinted: "none" });
      } finally {
        releaseTurn2();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    }

    const unmapped = [...graphKeys].filter((k) => !covered.has(k) && !(k in UNREACHED_STATES));
    const stale = Object.keys(UNREACHED_STATES).filter((k) => !graphKeys.has(k) || covered.has(k));
    expect(unmapped).toEqual([]);
    expect(stale).toEqual([]);
    // Each command's end is checked before the next one starts, so the test
    // waits on at most one that hangs: up to the 8 s needle bound, then the
    // 15 s exit bound, then 2 s to reap it after the kill, 25 s in all. TLC's
    // graph and the other commands take about 2 s more, and 60 s is twice that
    // sum, so the driver prints the wait even on a slow runner (FXC-3856).
  }, 60_000);
});

// A tool call that needs permission, asked with --json --prompt-permissions.
// A hung-up pty must end the run quietly (129) with no tool run, as it does
// on macOS, where the pty still reads as a tty. A closed pipe on stdin has no
// terminal to hang up, so it keeps the refusal and the exit 1 of the run.
const PERMISSION_ASK_ARGV = [
  "ask",
  "--no-save",
  "--json",
  "--prompt-permissions",
  "--permission-mode",
  "ask",
  "Create probe_perm_test.",
];

describe.skipIf(!PYTHON)("CliHangup permission prompt on a hung-up terminal", () => {
  async function withPermissionGateway(run: (env: Record<string, string>, workspace: string) => Promise<void>) {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wfd-perm-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("drv_perm_call")) return fakeGatewayFinalText("Permission step done.");
      return fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "drv_perm_call",
          toolName: "shell",
          input: { action: "run", command: "touch probe_perm_test" },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 2 }, outputTokens: { total: 10 } } },
      ]);
    });
    try {
      await run(
        {
          HOME: home,
          AI_GATEWAY_API_KEY: "drv-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        },
        workspace,
      );
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }

  test("a permission prompt on a hung-up pty ends quietly with 129 and runs no tool", async () => {
    await withPermissionGateway(async (env, workspace) => {
      // stdin, stdout and stderr all sit on the pty that hung up, as in a real hang-up.
      const observed = await runPty({ mode: "immediate_hung_err", argv: PERMISSION_ASK_ARGV, cwd: workspace, env });
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(existsSync(join(workspace, "probe_perm_test"))).toBe(false);
    });
  }, 30_000);

  test("a permission prompt with stdin on a hung-up pty and live output ends with 129, no refusal, and runs no tool", async () => {
    await withPermissionGateway(async (env, workspace) => {
      const observed = await runPty({ mode: "immediate_hung_in", argv: PERMISSION_ASK_ARGV, cwd: workspace, env });
      expect(observed.status).toBe(129);
      expect(observed.stderr).not.toContain("fx ask:");
      expect(existsSync(join(workspace, "probe_perm_test"))).toBe(false);
    });
  }, 30_000);

  test("a permission prompt with stdin on a closed pipe keeps the refusal, exit 1, and runs no tool", async () => {
    await withPermissionGateway(async (env, workspace) => {
      const proc = Bun.spawn([binary, ...PERMISSION_ASK_ARGV], {
        cwd: workspace,
        env: testEnvironment(env),
        stdin: "pipe",
        stdout: "pipe",
        stderr: "pipe",
      });
      proc.stdin.end();
      const [, stderr, status] = await Promise.all([
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
        proc.exited,
      ]);
      expect(status).toBe(1);
      expect(stderr).toContain("fx ask: this action needs your approval, and fx ask can't ask you\n");
      expect(existsSync(join(workspace, "probe_perm_test"))).toBe(false);
    });
  }, 30_000);
});

// A browser launcher on PATH records each call, so a test can tell whether a sign-in opened one.
function fakeBrowserLauncher(root: string): { dir: string; opened: string } {
  const dir = join(root, "bin");
  const opened = join(root, "opened.log");
  mkdirSync(dir, { recursive: true });
  for (const name of ["open", "xdg-open"]) {
    writeFileSync(join(dir, name), `#!/bin/sh\nprintf '%s\\n' "$*" >> '${opened}'\n`, { mode: 0o755 });
  }
  return { dir, opened };
}

const HUNG_UP_STDIN_SIGN_INS: Array<{ name: string; argv: string[]; env: (issuer: string) => Record<string, string> }> = [
  {
    name: "codex",
    argv: ["login", "codex"],
    env: (issuer) => ({ FX_TEST_CHATGPT_ISSUER_URL: issuer, FX_TEST_CHATGPT_TOKEN_URL: `${issuer}/oauth/token` }),
  },
  {
    name: "grok",
    argv: ["login", "grok"],
    env: (issuer) => ({ FX_TEST_GROK_ISSUER_URL: issuer, FX_TEST_GROK_TOKEN_URL: `${issuer}/oauth/token` }),
  },
  {
    name: "google",
    argv: ["login", "google"],
    env: (issuer) => ({
      FX_TEST_GOOGLE_AUTH_URL: `${issuer}/authorize`,
      FX_TEST_GOOGLE_TOKEN_URL: `${issuer}/oauth/token`,
      FX_TEST_GOOGLE_CLIENT_ID: "test-client-id",
      FX_TEST_GOOGLE_CLIENT_SECRET: "test-client-secret",
    }),
  },
];

describe.skipIf(!PYTHON)("sign-in on a hung-up stdin", () => {
  for (const signIn of HUNG_UP_STDIN_SIGN_INS) {
    test(`fx login ${signIn.name} with stdin hung up and stdout live ends quietly and opens no browser`, async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-login-hung-in-${signIn.name}-`)));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const browser = fakeBrowserLauncher(root);
      const issuer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          const base = `http://127.0.0.1:${issuer.port}`;
          return Response.json({
            issuer: base,
            authorization_endpoint: `${base}/authorize`,
            token_endpoint: `${base}/oauth/token`,
            revocation_endpoint: `${base}/oauth/revoke`,
          });
        },
      });
      try {
        const observed = await runPty({
          mode: "immediate_hung_in",
          argv: signIn.argv,
          cwd: root,
          env: {
            HOME: home,
            PATH: `${browser.dir}:${process.env.PATH ?? ""}`,
            ...signIn.env(`http://127.0.0.1:${issuer.port}`),
          },
        });
        expect(observed).toEqual({ status: 129, stderr: "" });
        expect(existsSync(browser.opened)).toBe(false);
      } finally {
        issuer.stop(true);
        rmSync(root, { recursive: true, force: true });
      }
    }, 30_000);
  }
});

// A fake OAuth origin that answers every request with its discovery document and counts the requests,
// so a sign-in that asks it anything before the hang-up check fails the count.
function countingOAuthOrigin(): { origin: string; requests: () => number; stop: () => void } {
  let count = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      count += 1;
      const base = `http://127.0.0.1:${server.port}`;
      if (new URL(request.url).pathname === "/oauth/device") {
        return Response.json({
          device_code: "device-code",
          user_code: "TEST-CODE",
          verification_uri: `${base}/verify`,
          verification_uri_complete: `${base}/verify?code=TEST-CODE`,
          expires_in: 300,
          interval: 1,
        });
      }
      return Response.json({
        issuer: base,
        authorization_endpoint: `${base}/authorize`,
        device_authorization_endpoint: `${base}/oauth/device`,
        token_endpoint: `${base}/oauth/token`,
        revocation_endpoint: `${base}/oauth/revoke`,
      });
    },
  });
  return { origin: `http://127.0.0.1:${server.port}`, requests: () => count, stop: () => server.stop(true) };
}

// Every CLI sign-in, the gateway device flow included, ends before it writes its address to stdout,
// asks its origin anything, or opens a browser: each test below checks all three. The quiet exit is
// `tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`.
const SIGN_INS_ON_HUNG_UP_STDIN: typeof HUNG_UP_STDIN_SIGN_INS = [
  { name: "vercel", argv: ["login", "vercel"], env: (origin) => ({ FX_TEST_OAUTH_ISSUER_URL: origin }) },
  ...HUNG_UP_STDIN_SIGN_INS,
];

describe.skipIf(!PYTHON)("sign-in prints no address on a hung-up stdin", () => {
  for (const signIn of SIGN_INS_ON_HUNG_UP_STDIN) {
    test(`fx login ${signIn.name} with stdin hung up and stdout captured prints no address and makes no request`, async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-login-hung-in-quiet-${signIn.name}-`)));
      const home = join(root, "home");
      mkdirSync(join(home, ".fx"), { recursive: true });
      const browser = fakeBrowserLauncher(root);
      const origin = countingOAuthOrigin();
      try {
        const observed = await runPty({
          mode: "immediate_hung_in",
          argv: signIn.argv,
          cwd: root,
          env: browserFlowEnv(home, browser.dir, signIn.env(origin.origin)),
          captureStdout: true,
        });
        expect(observed).toEqual({ status: 129, stderr: "", stdout: "" });
        expect(existsSync(browser.opened)).toBe(false);
        expect(origin.requests()).toBe(0);
      } finally {
        origin.stop();
        rmSync(root, { recursive: true, force: true });
      }
    }, 30_000);
  }
});

describe.skipIf(!PYTHON)("fx login vercel wait on a live pty", () => {
  test("closing the terminal during Waiting for authentication exits 129 quietly within about 1 s", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-login-vercel-wait-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const issuer = startFakeIssuer({ pendingDeviceSignIn: true });
    let ptyClosedAt = 0;
    try {
      const observed = await runPty({
        mode: "wait_needle",
        argv: ["login", "vercel"],
        cwd: root,
        needle: "Waiting for authentication",
        env: { HOME: home, FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl },
        onPtyClosed: () => {
          ptyClosedAt = performance.now();
        },
      });
      const exitedAfterMs = performance.now() - ptyClosedAt;
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(exitedAfterMs).toBeLessThan(1500);
    } finally {
      issuer.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});

// The install config `fx slack install` reads from its origin before its browser step.
function slackInstallOrigin(): { origin: string; stop: () => void } {
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      if (new URL(request.url).pathname !== "/api/slack/install/config") return new Response("", { status: 404 });
      return Response.json({
        client_id: "123.456",
        app_id: "AFX",
        team_id: "TVERCEL",
        scope: "app_mentions:read",
        redirect_uri: "https://fx.sh/api/slack/oauth/callback",
      });
    },
  });
  return { origin: `http://127.0.0.1:${server.port}`, stop: () => server.stop(true) };
}

// An HTTP MCP server that asks for a sign-in, with the OAuth metadata that lets `fx mcp login` build
// its authorize URL. The URL reaches the PATH launcher, so a test can tell a browser call happened.
function mcpOAuthServer(): { url: string; stop: () => void } {
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      const origin = `http://127.0.0.1:${server.port}`;
      const { pathname } = new URL(request.url);
      if (pathname === "/.well-known/oauth-protected-resource/mcp") {
        return Response.json({ resource: `${origin}/mcp`, authorization_servers: [origin], scopes_supported: ["tools.read"] });
      }
      if (pathname === "/.well-known/oauth-authorization-server") {
        return Response.json({
          issuer: origin,
          authorization_endpoint: `${origin}/authorize`,
          token_endpoint: `${origin}/token`,
          response_types_supported: ["code"],
          grant_types_supported: ["authorization_code", "refresh_token"],
          token_endpoint_auth_methods_supported: ["none"],
          code_challenge_methods_supported: ["S256"],
        });
      }
      return new Response("", {
        status: 401,
        headers: { "www-authenticate": `Bearer resource_metadata="${origin}/.well-known/oauth-protected-resource/mcp", scope="tools.read"` },
      });
    },
  });
  return { url: `http://127.0.0.1:${server.port}/mcp`, stop: () => server.stop(true) };
}

// The server as a configured HTTP MCP server with a client id, so `fx mcp login` needs no registration.
// A callback port pins the loopback port the sign-in binds.
function writeMcpConfig(home: string, url: string, callbackPort?: number) {
  const oauth = { client_id: "fx-mcp-hangup-test", scopes: ["tools.read"], ...(callbackPort ? { callback_port: callbackPort } : {}) };
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({ mcp: { fixture: { type: "http", url, oauth, startup_timeout_ms: 5000 } } }),
  );
}

// The environment of a browser flow: the PATH launcher stands in for the browser.
function browserFlowEnv(home: string, browserDir: string, extra: Record<string, string>): Record<string, string> {
  return {
    HOME: home,
    PATH: `${browserDir}:${process.env.PATH ?? ""}`,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_SOUND: "0",
    ...extra,
  };
}

describe.skipIf(!PYTHON)("browser flows on a hung-up stdin", () => {
  test("fx slack install with stdin on a hung-up pty and live output ends quietly and opens no browser", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-hung-slack-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const origin = slackInstallOrigin();
    try {
      const observed = await runPty({
        mode: "immediate_hung_in",
        argv: ["slack", "install"],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { FX_TEST_SLACK_ORIGIN: origin.origin }),
      });
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(existsSync(browser.opened)).toBe(false);
    } finally {
      origin.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx slack install with stdin on a hung-up pty and an unreachable origin ends quietly before its config request", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-hung-slack-closed-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const closed = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") });
    const origin = `http://127.0.0.1:${closed.port}`;
    closed.stop(true);
    try {
      const observed = await runPty({
        mode: "immediate_hung_in",
        argv: ["slack", "install"],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { FX_TEST_SLACK_ORIGIN: origin }),
      });
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(existsSync(browser.opened)).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx slack install with stdin on a closed pipe still opens its browser", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-pipe-slack-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const origin = slackInstallOrigin();
    try {
      const observed = await runPty({
        mode: "immediate_closed_pipe_in",
        argv: ["slack", "install"],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { FX_TEST_SLACK_ORIGIN: origin.origin }),
        endWhenFile: browser.opened,
      });
      expect(existsSync(browser.opened)).toBe(true);
      expect(observed.status).not.toBe(129);
    } finally {
      origin.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx mcp login with stdin on a hung-up pty and a browser to open ends quietly and opens no browser", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-hung-mcp-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const server = mcpOAuthServer();
    writeMcpConfig(home, server.url);
    // DISPLAY lets fx open a browser on Linux, where a browser needs a display.
    const env = browserFlowEnv(home, browser.dir, { DISPLAY: ":0" });
    try {
      const observed = await runPty({ mode: "immediate_hung_in", argv: ["mcp", "login", "fixture"], cwd: root, env });
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(existsSync(browser.opened)).toBe(false);
    } finally {
      server.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx mcp login with stdin on /dev/null and stdout on a hung-up pty ends quietly and opens no browser", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-hung-out-mcp-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const server = mcpOAuthServer();
    writeMcpConfig(home, server.url);
    try {
      const observed = await runPty({
        mode: "immediate_hung_out",
        argv: ["mcp", "login", "fixture"],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { DISPLAY: ":0" }),
      });
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(existsSync(browser.opened)).toBe(false);
    } finally {
      server.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx mcp add of a server that needs a login, with stdin on a hung-up pty, ends quietly, keeps the server, and opens no browser", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-hung-add-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const server = mcpOAuthServer();
    try {
      const observed = await runPty({
        mode: "immediate_hung_in",
        argv: ["mcp", "add", "fixture", server.url],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { DISPLAY: ":0" }),
        captureStdout: true,
      });
      expect(observed.status).toBe(129);
      expect(observed.stderr).toBe("");
      expect(observed.stdout).not.toContain("needs a login");
      expect(existsSync(browser.opened)).toBe(false);
      expect(readFileSync(join(home, ".fx", "mcp.json"), "utf8")).toContain("fixture");
    } finally {
      server.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx mcp login with stdin on a closed pipe still opens its browser", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-browser-pipe-mcp-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const server = mcpOAuthServer();
    writeMcpConfig(home, server.url);
    const env = browserFlowEnv(home, browser.dir, { DISPLAY: ":0" });
    try {
      const observed = await runPty({ mode: "immediate_closed_pipe_in", argv: ["mcp", "login", "fixture"], cwd: root, env, endWhenFile: browser.opened });
      expect(existsSync(browser.opened)).toBe(true);
      expect(observed.status).not.toBe(129);
    } finally {
      server.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});

describe.skipIf(!PYTHON)("mcp login with --no-browser on a hung-up stdin", () => {
  test("fx mcp login --no-browser with stdin on a hung-up pty prints no address and ends quietly", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-mcp-nobrowser-hung-in-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const server = mcpOAuthServer();
    writeMcpConfig(home, server.url);
    try {
      const observed = await runPty({
        mode: "immediate_hung_in",
        argv: ["mcp", "login", "--no-browser", "fixture"],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { DISPLAY: ":0" }),
        captureStdout: true,
      });
      expect(observed).toEqual({ status: 129, stderr: "", stdout: "" });
      expect(existsSync(browser.opened)).toBe(false);
    } finally {
      server.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("fx mcp login --no-browser with stdin on a hung-up pty and its callback port in use ends quietly with 129", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-mcp-nobrowser-port-hung-in-")));
    const home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true });
    const browser = fakeBrowserLauncher(root);
    const server = mcpOAuthServer();
    const occupied = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") });
    writeMcpConfig(home, server.url, occupied.port);
    try {
      const observed = await runPty({
        mode: "immediate_hung_in",
        argv: ["mcp", "login", "--no-browser", "fixture"],
        cwd: root,
        env: browserFlowEnv(home, browser.dir, { DISPLAY: ":0" }),
      });
      expect(observed).toEqual({ status: 129, stderr: "" });
      expect(existsSync(browser.opened)).toBe(false);
    } finally {
      occupied.stop(true);
      server.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});

describe.skipIf(!PYTHON)("ask answer on a hung-up stdout", () => {
  async function withAskGateway(run: (env: Record<string, string>, workspace: string) => Promise<void>) {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-hung-out-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    const gateway = startDynamicFakeGateway(() => fakeGatewayFinalText("Hi there."));
    try {
      await run(
        {
          HOME: home,
          AI_GATEWAY_API_KEY: "drv-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        },
        workspace,
      );
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }

  test("fx ask --no-save hi with stdout on a pty that hung up before launch ends quietly with 129 and empty stderr", async () => {
    await withAskGateway(async (env, workspace) => {
      const observed = await runPty({ mode: "immediate_hung_out", argv: ["ask", "--no-save", "hi"], cwd: workspace, env });
      expect(observed).toEqual({ status: 129, stderr: "" });
    });
  }, 30_000);

  test("fx ask --no-save hi with stdout to a file still exits 0", async () => {
    await withAskGateway(async (env, workspace) => {
      const observed = await runPty({ mode: "immediate_file_out", argv: ["ask", "--no-save", "hi"], cwd: workspace, env });
      expect(observed).toEqual({ status: 0, stderr: "" });
    });
  }, 30_000);
});

// The terminal hangs up while fx waits for the model, and the answer then
// streams a line that is not finished yet, here an open bold span. Such a line
// reaches the screen as a provisional tail, and the hang-up must end the run
// quietly, not crash it.
describe.skipIf(!PYTHON)("fx ask answer that streams after a hang-up", () => {
  test("fx ask whose terminal hangs up before an unfinished line streams ends quietly with 129", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-tail-hangup-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    let releaseReply!: () => void;
    const replyGate = new Promise<void>((resolve) => {
      releaseReply = resolve;
    });
    const gateway = startDynamicFakeGateway(async () => {
      await replyGate;
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: "An answer with **bold" },
        { type: "text-delta", id: "answer_1", delta: " text still open" },
        { type: "text-delta", id: "answer_1", delta: " and more words" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 2 }, outputTokens: { total: 10 } } },
      ]);
    });
    try {
      const observed = await runPty({
        mode: "ask_stream",
        argv: ["ask", "--no-save", "Reply."],
        cwd: workspace,
        needle: "Working",
        onPtyClosed: () => releaseReply(),
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "drv-key",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        },
      });
      expect(observed).toEqual({ status: 129, stderr: "" });
    } finally {
      releaseReply();
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});

describe.skipIf(!PYTHON)("the driver's log line", () => {
  test("names a child's own SIGKILL as its cause, not as a kill by the driver", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-cli-hangup-planted-")));
    const planted = join(root, "dies-of-its-own-sigkill");
    writeFileSync(planted, "#!/bin/sh\nkill -9 $$\n", { mode: 0o700 });
    const log = spyOn(console, "log");
    try {
      expect(await runPty({ mode: "immediate", bin: planted, argv: [], cwd: root, env: {} })).toEqual({ status: -9, stderr: "" });
      const ends = log.mock.calls.map((call) => String(call[0])).filter((line) => line.startsWith("cli_hangup: dies-of-its-own-sigkill (immediate) ended"));
      expect(ends).toHaveLength(1);
      expect(ends[0]).toEndWith(", ended by signal 9 (SIGKILL), which the driver did not send");
    } finally {
      log.mockRestore();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});

describe.skipIf(!PYTHON)("the driver's needle wait", () => {
  test("a child that closes its stderr before its needle and reads its terminal ends on the hang-up, not by the driver's kill", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-cli-hangup-planted-")));
    // Its stderr has a terminal of its own, so closing it ends the wait. Only the closed stdin terminal ends the read.
    const planted = join(root, "closes-stderr-then-reads");
    // macOS's /bin/sh, bash 3.2, takes the terminal as its controlling terminal, so the hang-up would end it
    // with SIGHUP before its read ends. It ignores SIGHUP, so only the closed terminal ends its read.
    writeFileSync(planted, "#!/bin/sh\ntrap '' HUP\nexec 2>&-\nwhile read -r _; do :; done\nexit 3\n", { mode: 0o700 });
    try {
      await expect(runPty({ mode: "separate_err", bin: planted, argv: [], cwd: root, env: {}, needle: "READY" })).rejects.toThrow(
        'never showed "READY" on its terminal or in its stderr file before it ended 3,',
      );
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});
