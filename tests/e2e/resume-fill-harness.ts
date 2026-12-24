// The resumed-history fill harness shared by `tui-resume-history-fill.test.ts`
// and `tests/tla/drivers/flow_ledger/driver.ts`: it seeds a session with a
// numbered history, resumes it with a live turn, and reads what each frame
// showed from fx's own terminal tape (`FX_RECORD`).
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { NONBLOCKING_TTY, owedAnywhere, owesTerminal, refusalOfStoppedTerminal, requireTerminalScope, stopBusyReader } from "./busy-terminal";
import { bunSpawnFx } from "./fx-spawn";
import { replayGrids } from "./info-panel";
import { readTapeFrames, type TapeFrame } from "./render-lab/tape";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  composerContains,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  tmuxRawPasteFlags,
  turnSettled,
} from "./tmux-helpers";

export const TIMEOUT = 30_000;
export const PROMPT = "Read the three files.";
export const PROMPT_ROW = `┃ ${PROMPT}`;
export const SECOND = "Then list them.";
export const DONE = "RESUME_FILL_DONE_7d1";
/// One resumed frame's byte budget (128 KiB) plus the screen and footer.
export const FRAME_BYTES = 160 * 1024;
const LINE_FILL = "alpha beta gamma delta ".repeat(15).trimEnd();
/// A narrow row can end right after the number, where the wrap drops the space.
const HISTORY_ROW = /^ {2}history line (\d{5})(?: |$)/;
/// A row of the reply `replyWhileStopped` streams (`replyRows`).
const REPLY_ROW = /^\s*reply row (\d{5})(?: |$)/;
const SYNC_START = "\x1b[?2026h";
const SYNC_END = "\x1b[?2026l";
/// The kind of an `FX_RECORD` tape record that holds terminal input fx read.
const STDIN_RECORD = 2;
/// The kind of an `FX_RECORD` tape record that holds a resize.
const RESIZE_RECORD = 3;
/// The rows of the terminal the session runs in.
const SCREEN_ROWS = 40;

/// How a cut frame's cleanup starts: CAN, then the hyperlink and style reset.
const RECOVERY_START = "\x18\x1b]8;;\x1b\\\x1b[0m";
/// How an OSC 9;4 progress report starts.
const PROGRESS_REPORT = "\x1b]9;4;";
export const TRANSCRIPT_VIEW_HINT = "esc close   pgup/pgdn scroll";

/// The marks of fx's output that the harness reads.
const MARKS = { sync_start: SYNC_START, sync_end: SYNC_END, recovery_start: RECOVERY_START, progress: PROGRESS_REPORT } as const;
export type MarkName = keyof typeof MARKS;
const MARK_ENTRIES = Object.entries(MARKS) as [MarkName, string][];

/// One fact of fx's output, at its offset in the one byte stream of all its
/// writes. A busy terminal can take a mark's first bytes in one write and the
/// rest in a later one, with a resize between them, so a mark happens where
/// its first byte is in that stream, not in a write; `record` is the tape
/// record of the write that finished it. A resize is at the offset where the
/// terminal took it, after the bytes written before it, and a write spans its
/// own bytes.
export type OutputEvent =
  | { type: "mark"; mark: MarkName; at: number; record: number }
  | { type: "resize"; at: number; record: number }
  | { type: "write"; at: number; end: number; record: number };

/// At one offset, a resize comes before the write that starts there, and a
/// write before the marks in it.
const EVENT_RANK = { resize: 0, write: 1, mark: 2 } as const;

/// The longest part of a mark that the writes before the one finishing it
/// can hold.
const CARRY_BYTES = Math.max(...MARK_ENTRIES.map(([, bytes]) => bytes.length)) - 1;

/// Every write, resize, and mark of a tape's records, ordered by stream offset.
export function outputEvents(records: readonly TapeFrame[]): OutputEvent[] {
  const events: OutputEvent[] = [];
  let at = 0;
  let carry = "";
  for (const record of records) {
    if (record.kind === RESIZE_RECORD) {
      events.push({ type: "resize", at, record: record.index });
      continue;
    }
    if (record.kind !== 1) continue;
    const payload = record.payload.toString("latin1");
    events.push({ type: "write", at, end: at + payload.length, record: record.index });
    const text = carry + payload;
    const textAt = at - carry.length;
    for (const [mark, bytes] of MARK_ENTRIES) {
      // Only the marks this write finishes: each ends in its own bytes.
      for (let i = text.indexOf(bytes, Math.max(0, carry.length - bytes.length + 1)); i !== -1; i = text.indexOf(bytes, i + bytes.length)) {
        events.push({ type: "mark", mark, at: textAt + i, record: record.index });
      }
    }
    at += payload.length;
    carry = text.slice(Math.max(0, text.length - CARRY_BYTES));
  }
  return events.sort((x, y) => x.at - y.at || EVENT_RANK[x.type] - EVENT_RANK[y.type]);
}

/// A frame fx's output ended: `record` is the write that finished its
/// SYNC_END. It straddled a resize when the resize came after its SYNC_START's
/// first byte and before its SYNC_END's last, while its owed tail was still
/// going out. It is a cut frame's cleanup (`terminal_diff`
/// recoveryBytes) when a RECOVERY_START begins after its start, or after the
/// frame before it when it has no SYNC_START.
export type EndedFrame = { record: number; straddled: boolean; cleanup: boolean };

export function endedFrames(events: readonly OutputEvent[]): EndedFrame[] {
  const resizes = events.filter((event) => event.type === "resize").map((event) => event.at);
  const frames: EndedFrame[] = [];
  let start: number | undefined;
  let recovery = false;
  for (const event of events) {
    if (event.type !== "mark") continue;
    if (event.mark === "sync_start" && start === undefined) {
      start = event.at;
      recovery = false;
    } else if (event.mark === "recovery_start") {
      recovery = true;
    } else if (event.mark === "sync_end") {
      const end = event.at + SYNC_END.length;
      const from = start;
      const straddled = from !== undefined && resizes.some((resize) => from < resize && resize < end);
      frames.push({ record: event.record, straddled, cleanup: recovery });
      start = undefined;
      recovery = false;
    }
  }
  return frames;
}

export type Scenario = {
  lines: number;
  /// `launch` passes the prompt to `fx --resume`; `typed` sends it once the
  /// composer shows; `picker` opens the session from `fx -r` and types it.
  send: "launch" | "typed" | "picker";
  /// The prompt; by default `PROMPT`. A reply in another script needs a
  /// prompt in its language, or fx's response-language check drops the reply
  /// and asks again (`language_retries`).
  prompt?: string;
  /// The terminal's columns; by default 100. At a narrow width the status
  /// lines wrap, so one that replaces another can take fewer rows. The
  /// prompt's row must still fit on one row.
  cols?: number;
  /// The turn's first step: read a file, or run a shell command that prints
  /// a line every few milliseconds, so its row replaces itself many times.
  tool?: "read" | "storm";
  /// Runs while the history is still owed, after the prompt is sent. `trace`
  /// reads fx's trace so far.
  duringFill?: (terminal: TmuxSession, trace: () => string, steps: FillSteps) => Promise<void>;
  /// Sends Esc while the turn's request waits, then a second prompt.
  escThenSecond?: boolean;
  /// Sends Esc while the turn's request waits, and nothing after it: the
  /// stopped turn's "Cancelled" stays the last row while the fill goes on,
  /// and the turn ends there, with no reply.
  escOnly?: boolean;
  /// Runs once every history row is written, while the turn still waits.
  afterFill?: (terminal: TmuxSession) => Promise<void>;
  /// Lowers the per-frame history budget via `FX_TEST_HISTORY_SLICE_BYTES`
  /// for tests that assert mid-fill state before sending a prompt.
  sliceBytes?: number;
  /// Holds resumed-history catch-up slices via `FX_TEST_HISTORY_FILL_RELEASE`
  /// until the prompt is submitted (default for `send !== "launch"`) or
  /// `steps.releaseFill()` is called.
  holdFill?: boolean;
  /// The key `duringFill` types. The run reports what the frames after fx
  /// read it wrote (`key_frame`).
  typedKey?: string;
  /// The fx build to run; the tape is read with this checkout's build.
  bin?: string;
  /// Starts fx on a terminal whose writes do not wait (`O_NONBLOCK`), as a
  /// tty another program left that way is: when tmux does not read fast
  /// enough, fx's writes stop part way with `EAGAIN`.
  busyTerminal?: boolean;
  /// Stops the terminal's reader, the test's own tmux server: at fx's start,
  /// or once the turn has started. fx's next frames fill the terminal, and the
  /// reader resumes once fx's trace shows a write the terminal refused
  /// (`err=WouldBlock`), and with `toolWhileStopped` once the turn's tool rows
  /// have landed too. fx's CPU time and the frames it plans meanwhile are
  /// measured.
  stopReader?: "at_start" | "after_turn_starts";
  /// With `stopReader`: the gateway answers the turn's first request with its
  /// tool call only after the stopped terminal refused a write, so the tool's
  /// rows land while fx waits to recover from that frame.
  toolWhileStopped?: boolean;
  /// With `toolWhileStopped`: the turn's reply streams these lines while the
  /// terminal is still stopped, and the reader resumes once fx's trace shows
  /// them in its transcript (`assistant tail applied`).
  textWhileStopped?: string;
  /// With `stopReader: "after_turn_starts"`: the turn's reply streams this
  /// many rows right after the reader stops, then one row of its text more
  /// each time fx has painted, until the stopped terminal refuses a write, so
  /// the first write it refuses is the live append of the reply. The run
  /// reports whether each numbered reply row landed once, in order (`reply`).
  replyWhileStopped?: number;
  /// What each row `replyWhileStopped` streams shows after its number; by
  /// default plain words. The run reports the rows whose text did not reach
  /// tmux's grid whole (`reply_damaged`).
  replyRowText?: string;
  /// With `replyWhileStopped`: the reply ends before the run waits for every
  /// row to reach scrollback. Rows of one paragraph can still rewrap while
  /// it grows, so fx holds them back until the reply ends.
  replyEndsBeforeFill?: boolean;
  /// With `stopReader`: once the stopped terminal refused a write, its size
  /// changes (`stty` on fx's tty, which needs no tmux), so fx redraws the
  /// whole flow after the reader resumes.
  resizeWhileStopped?: { cols: number; rows: number };
  /// Once fx has recovered from every cut and the turn has ended, a program
  /// outside fx clears the screen and its scrollback on fx's tty, and the run
  /// reports the cursor checks fx made at the next key (`native_clear`).
  clearAfterRecovery?: boolean;
  /// With `stopReader: "after_turn_starts"`: the terminal shows progress
  /// (OSC 9;4), and the reader stays stopped until the running turn has
  /// written `reports` progress reports the terminal could not take
  /// (`terminal_progress.keepalive_interval_ms` apart). The run then reports
  /// how many progress reports the terminal got when it read again
  /// (`progress`).
  progressWhileStopped?: { reports: number };
  /// With `busyTerminal`: fx runs behind a relay that stands for a terminal
  /// on a slow link, which stops reading fx's output while fx still gets
  /// keys. Once every history row is written and fx owes nothing, the relay
  /// stops reading, and the terminal is resized, so fx's redraw is cut and
  /// its tail owed. With `progressReports`, the relay reads again after the
  /// running turn wrote that many progress reports (5 s apart) the terminal
  /// could not take, and the run goes on (`held_redraw`). With `quit`, Ctrl+C
  /// is pressed twice while the relay still reads nothing, and the run
  /// returns how fx ended (`quit`). With `suspend`, fx runs under job control,
  /// and Ctrl+Z is pressed while the relay still reads nothing; once fx
  /// stops, it is continued, the relay reads again, and Ctrl+C twice ends fx
  /// after its redraw (`suspend`).
  heldRedraw?:
    | { progressReports: number; quit?: never; suspend?: never }
    | { quit: true; progressReports?: never; suspend?: never }
    | { suspend: true; progressReports?: never; quit?: never };
};

/// The relay `heldRedraw` puts between tmux and fx: fx runs on a terminal of
/// the relay's own, whose size follows tmux's. The relay passes keys to fx at
/// all times and passes fx's output on only while it reads: SIGUSR1 stops
/// that, and the file `held` in its folder then says so; SIGUSR2 reads again.
/// fx leads a session of its own, whose process group is orphaned, so the
/// kernel discards a stop signal to it. With `--job-control` first, fx runs
/// as a login shell runs a job instead: in its own foreground process group,
/// in a session that the relay's terminal controls, under a parent that waits
/// through a stop, so Ctrl+Z stops it.
/// It writes fx's process id to `fx.pid` and its own to `relay.pid`, reads
/// what fx left once fx ends,
/// and then writes fx's exit status to `exit` through a rename, so `exit`
/// holds the whole status from the moment it shows.
const READ_HOLDING_RELAY = String.raw`
import fcntl, os, pty, select, signal, subprocess, sys, termios, tty
folder, argv = sys.argv[1], sys.argv[2:]
job_control = argv[:1] == ["--job-control"]
if job_control: argv = argv[1:]
JOB_PARENT = """
import os, signal, sys
folder, argv = sys.argv[1], sys.argv[2:]
signal.signal(signal.SIGTTOU, signal.SIG_IGN)
pid = os.fork()
if pid == 0:
    os.setpgid(0, 0)
    os.tcsetpgrp(0, os.getpid())
    signal.signal(signal.SIGTTOU, signal.SIG_DFL)
    os.execvp(argv[0], argv)
with open(os.path.join(folder, "fx.pid.tmp"), "w") as f: f.write(str(pid))
os.replace(os.path.join(folder, "fx.pid.tmp"), os.path.join(folder, "fx.pid"))
while True:
    _, status = os.waitpid(pid, os.WUNTRACED)
    if os.WIFSTOPPED(status): continue
    if os.WIFSIGNALED(status):
        # SIGKILL's action cannot be set, and it is already the default.
        if os.WTERMSIG(status) != signal.SIGKILL: signal.signal(os.WTERMSIG(status), signal.SIG_DFL)
        os.kill(os.getpid(), os.WTERMSIG(status))
    sys.exit(os.WEXITSTATUS(status))
"""
master, slave = pty.openpty()
def follow_size():
    fcntl.ioctl(master, termios.TIOCSWINSZ, fcntl.ioctl(0, termios.TIOCGWINSZ, bytes(8)))
follow_size()
def take_terminal(): fcntl.ioctl(0, termios.TIOCSCTTY, 0)
if job_control:
    fx = subprocess.Popen([sys.executable, "-c", JOB_PARENT, folder] + argv, stdin=slave, stdout=slave, start_new_session=True, preexec_fn=take_terminal)
else:
    fx = subprocess.Popen(argv, stdin=slave, stdout=slave, start_new_session=True)
    with open(os.path.join(folder, "fx.pid"), "w") as f: f.write(str(fx.pid))
os.close(slave)
while not os.path.exists(os.path.join(folder, "fx.pid")):
    if fx.poll() is not None: sys.exit(1)
    select.select([], [], [], 0.01)
with open(os.path.join(folder, "relay.pid"), "w") as f: f.write(str(os.getpid()))
wake_read, wake_write = os.pipe()
os.set_blocking(wake_write, False)
signal.set_wakeup_fd(wake_write)
state = {"hold": False, "ended": False}
def on_winch(*_):
    follow_size()
    os.kill(fx.pid, signal.SIGWINCH)
signal.signal(signal.SIGUSR1, lambda *_: state.update(hold=True))
signal.signal(signal.SIGUSR2, lambda *_: state.update(hold=False))
signal.signal(signal.SIGCHLD, lambda *_: state.update(ended=fx.poll() is not None))
signal.signal(signal.SIGWINCH, on_winch)
tty.setraw(0)
held_file = os.path.join(folder, "held")
while True:
    reading = not state["hold"] or state["ended"]
    if reading and os.path.exists(held_file): os.remove(held_file)
    if not reading and not os.path.exists(held_file): open(held_file, "w").close()
    ready, _, _ = select.select([0, wake_read] + ([master] if reading else []), [], [])
    if wake_read in ready: os.read(wake_read, 64)
    if 0 in ready:
        keys = os.read(0, 4096)
        if keys: os.write(master, keys)
    if master in ready:
        try: out = os.read(master, 65536)
        except OSError: out = b""
        if not out: break
        view = memoryview(out)
        while view:
            view = view[os.write(1, view):]
status = fx.wait()
exit_file = os.path.join(folder, "exit")
with open(exit_file + ".tmp", "w") as f: f.write(str(status))
os.replace(exit_file + ".tmp", exit_file)
sys.exit(0)
`;


/// fx's exit status from the relay's `exit` file, or undefined while the file
/// holds no whole status. `Number("")` is 0, so a file read before its status
/// would otherwise pass for a clean exit.
export function exitStatus(exitFile: string): number | undefined {
  if (!existsSync(exitFile)) return undefined;
  const text = readFileSync(exitFile, "utf8");
  return /^-?\d+$/.test(text) ? Number(text) : undefined;
}

/// CPU seconds `pid` has used: from `/proc` on Linux, from `ps` elsewhere.
function cpuSeconds(pid: number): number {
  try {
    const fields = readFileSync(`/proc/${pid}/stat`, "utf8").split(") ")[1]!.split(" ");
    return (Number(fields[11]) + Number(fields[12])) / 100;
  } catch {
    const time = execFileSync("ps", ["-o", "time=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim();
    return time.split(":").reduce((total, part) => total * 60 + Number(part), 0);
  }
}

/// Frames a busy terminal could not take in one write, from fx's trace.
/// Every refused whole frame (`accepted_bytes=0 ... err=WouldBlock`) must enter
/// `state=recovering` instead of committing `state=stable` (`dropped_refused_whole_frames === 0`)
/// and must later reach a `state=stable` commit once POLLOUT clears `would_block`
/// (`retried_refused_whole_frames === refused_whole_frames`).
export function partialFrames(trace: string) {
  let refusedWholeFrames = 0;
  let droppedRefusedWholeFrames = 0;
  let retriedRefusedWholeFrames = 0;
  let awaitingRecoverCommit = false;
  let recoveringRefusals = 0;
  for (const line of trace.split("\n")) {
    if (/wire_frame bytes=\d+ accepted_bytes=0 .*err=WouldBlock/.test(line)) {
      if (awaitingRecoverCommit) droppedRefusedWholeFrames++;
      refusedWholeFrames++;
      awaitingRecoverCommit = true;
    } else if (line.includes("wire_frame bytes=")) {
      if (awaitingRecoverCommit) {
        droppedRefusedWholeFrames++;
        awaitingRecoverCommit = false;
      }
    } else if (line.includes("transcript_transition_commit state=recovering")) {
      if (awaitingRecoverCommit) {
        awaitingRecoverCommit = false;
        recoveringRefusals++;
      }
    } else if (line.includes("transcript_transition_commit state=")) {
      if (awaitingRecoverCommit) {
        droppedRefusedWholeFrames++;
        awaitingRecoverCommit = false;
      } else if (recoveringRefusals > 0) {
        retriedRefusedWholeFrames += recoveringRefusals;
        recoveringRefusals = 0;
      }
    }
  }
  if (awaitingRecoverCommit) droppedRefusedWholeFrames++;
  return {
    would_block: (trace.match(/wire_frame bytes=\d+ accepted_bytes=\d+ .*err=WouldBlock/g) ?? []).length,
    owed_frames: trace.split("[terminal] frame owed bytes=").length - 1,
    refused_whole_frames: refusedWholeFrames,
    dropped_refused_whole_frames: droppedRefusedWholeFrames,
    retried_refused_whole_frames: retriedRefusedWholeFrames,
    owed_bytes_sent: trace.split("[terminal] owed bytes sent ").length - 1,
    owed_drained: trace.split("[terminal] owed bytes drained").length - 1,
    recovering_commits: trace.split("transcript_transition_commit state=recovering").length - 1,
  };
}

/// The tails of the frames a busy terminal cut, from fx's tty writer: how
/// many reset frames (a resize's or theme change's replay) were cut and owed
/// their tail, how many frames fx planned while a cut frame's tail was still
/// owed, which it never does (`tests/tla/flow_ledger/FlowLedger.tla`
/// OneFrameOwed), and the bytes of the last tail still owed. A cut frame's
/// tail goes out before any other owed byte (`writeFrameBytes`), so it is out
/// once the owed bytes sent after its `frame owed bytes=N` add up to N.
export function owedFrameTails(trace: string) {
  let tail = 0;
  let resetPlanned = false;
  let resetsCut = 0;
  let framesWhileOwed = 0;
  for (const line of trace.split("\n")) {
    if (line.includes("transcript_transition_plan ")) {
      if (tail > 0) framesWhileOwed++;
      resetPlanned = line.includes("source_state=reset");
    } else if (line.includes("[terminal] frame owed bytes=")) {
      tail = Number(/frame owed bytes=(\d+)/.exec(line)![1]);
      if (resetPlanned) resetsCut++;
    } else if (line.includes("[terminal] owed bytes sent bytes=")) {
      tail = Math.max(0, tail - Number(/sent bytes=(\d+)/.exec(line)![1]));
    } else if (line.includes("[terminal] owed frame bytes dropped") || line.includes("[terminal] owed bytes dropped:")) {
      tail = 0;
    }
  }
  return { resets_cut: resetsCut, frames_while_owed: framesWhileOwed, tail_left: tail };
}

/// Steps that need the session's own tmux server.
export type FillSteps = {
  /// The terminal turns light, or dark again on the next call, as a real one
  /// reports it: tmux answers fx's background query from the pane's style,
  /// after the theme notification.
  switchTheme: () => void;
  /// Releases `FX_TEST_HISTORY_FILL_RELEASE` so owed history slices begin
  /// draining immediately.
  releaseFill: () => void;
};

let socketCounter = 0;

export async function waitFor(predicate: () => boolean, what: string, timeout = TIMEOUT * 4) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${what}.`);
}

/// How many reset frames (a resize's one-frame replay) the trace planned, and
/// whether the newest one committed.
export function resetFrames(trace: string) {
  const parts = trace.split("transcript_transition_plan source_state=reset");
  return { planned: parts.length - 1, committed: parts.at(-1)!.includes("transcript_transition_commit") };
}

/// Every history row is on the terminal: the last commit, of any state, is
/// stable with the view at the history's end, and the terminal is owed no
/// byte. While fx recovers from a cut its commits are `state=recovering`, and
/// the stable commit before the cut says nothing about the rows it still
/// owes; what fx still owes the terminal comes from its tty writer's own
/// `terminal_state` line (`owesTerminal`), which the `terminal` trace scope
/// logs, so a busy terminal's run traces it.
export function historyWritten(trace: string): boolean {
  const commits = [...trace.matchAll(/transcript_transition_commit state=(\w+)(?: start=\d+ visual_offset=(\d+) history_visual_offset=(\d+))?/g)];
  const last = commits.at(-1);
  if (last === undefined || last[1] !== "stable" || last[2] === undefined || last[2] !== last[3]) return false;
  return !owesTerminal(trace);
}

const REPLY_TEXT = LINE_FILL.slice(0, 60);

/// Whether `read`, what tmux showed, can be checked: fx owed the terminal
/// nothing when the read began (`before`, fx's trace then), it owed none and
/// cut no frame until the read ended (`after`), and the read shows what
/// `shows` asks for. While a cut frame's tail is owed, tmux holds only the frame's
/// first bytes, inside its open synchronized update: the turn's end can
/// already show while a row above it is half written.
export function paintedRead(read: string, before: string, after: string, shows: (read: string) => boolean = () => true): boolean {
  return !owesTerminal(before) && !owedAnywhere(after.slice(before.length)) && shows(read);
}

/// Whether a scrollback capture from tmux is settled: fx had written every
/// history row (`historyWritten(before)`), owed nothing and committed no new
/// frame while tmux answered, and tmux showed the cursor (`cursorVisible`):
/// synchronized frames begin with `\x1b[?2026h\x1b[?25l` and inline-composer
/// frames restore the cursor with `\x1b[?25h` at the end, so `#{cursor_flag}`
/// is `0` while tmux is mid-frame inside a catch-up scroll that temporarily
/// erases top viewport rows before repainting them. Views that intentionally
/// hide the cursor (such as the transcript viewer or a modal) keep
/// `#{cursor_flag}` at `0` even between frames, so this check applies only to
/// scenarios that end at the inline composer.
export function settledScrollbackRead(before: string, after: string, cursorVisible: boolean): boolean {
  const delta = after.slice(before.length);
  return cursorVisible &&
    historyWritten(before) &&
    !owedAnywhere(delta) &&
    !delta.includes("transcript_transition_commit state=");
}

/// Every read of tmux that a check compares goes through here. It reads
/// only while fx owes the terminal nothing, and reads again until the read
/// is `paintedRead` and `settled` returns null, returning both the read and
/// the settled trace snapshot.
async function readPainted(
  trace: () => string,
  what: string,
  read: () => Promise<string>,
  shows?: (read: string) => boolean,
  timeout = TIMEOUT * 2,
  settled?: (before: string, after: string) => string | null,
): Promise<{ value: string; trace: string }> {
  const deadline = Date.now() + timeout;
  let lastReason = "fx still owed the terminal bytes";
  for (;;) {
    const before = trace();
    if (owesTerminal(before)) {
      lastReason = "fx still owed the terminal bytes";
    } else {
      const value = await read();
      const after = trace();
      if (!paintedRead(value, before, after, shows)) {
        lastReason = owedAnywhere(after.slice(before.length))
          ? "fx owed the terminal bytes while tmux answered"
          : "tmux did not show the expected content";
      } else {
        const unsettled = settled?.(before, after) ?? null;
        if (unsettled === null) return { value, trace: after };
        lastReason = unsettled;
      }
    }
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${what} (${lastReason}).`);
    await Bun.sleep(25);
  }
}

/// The rows `replyWhileStopped` streams, numbered from 1.
function replyRows(count: number, text = REPLY_TEXT): string {
  return Array.from({ length: count }, (_, i) => `reply row ${String(i + 1).padStart(5, "0")} ${text}`).join("\n") + "\n";
}

/// The reply rows whose text tmux's grid does not hold whole: each row is
/// read with the rows it wraps onto, while it is shorter than its text, and
/// compared without spaces, which wrapping and indenting add.
export function damagedReplyRows(scrollback: string, count: number, text = REPLY_TEXT) {
  const want = text.replace(/\s/g, "");
  const joined = new Map<number, string>();
  let current: number | undefined;
  for (const row of scrollback.split("\n")) {
    const match = REPLY_ROW.exec(row);
    if (match) {
      current = Number(match[1]);
      joined.set(current, row.slice(match[0].length));
    } else if (current !== undefined && row.trim() !== "" && joined.get(current)!.replace(/\s/g, "").length < want.length) {
      joined.set(current, joined.get(current)! + row);
    } else {
      current = undefined;
    }
  }
  const damaged: number[] = [];
  for (let n = 1; n <= count; n++) {
    const got = joined.get(n);
    if (got !== undefined && got.replace(/\s/g, "") !== want) damaged.push(n);
  }
  return { damaged: damaged.length, first_damaged: damaged.slice(0, 5) };
}

export function scrollbackFacts(scrollback: string, lines: number, pattern = HISTORY_ROW) {
  const numbers: number[] = [];
  for (const row of scrollback.split("\n")) {
    const match = pattern.exec(row);
    if (match) numbers.push(Number(match[1]));
  }
  const seen = new Set(numbers);
  const missing: number[] = [];
  for (let n = 1; n <= lines && missing.length < 5; n++) if (!seen.has(n)) missing.push(n);
  let outOfOrder = 0;
  for (let i = 1; i < numbers.length; i++) if (numbers[i]! <= numbers[i - 1]!) outOfOrder++;
  return { history_rows: numbers.length, repeats: numbers.length - seen.size, out_of_order: outOfOrder, first_missing: missing };
}

/// What each complete frame showed, from the first frame that showed the
/// prompt row until the reply: the frames without it, and the largest write.
export function frameFacts(tapePath: string, framesRoot: string, promptRow = PROMPT_ROW) {
  const records = readTapeFrames(tapePath, { ignoreTruncatedTail: true });
  const writes = records.filter((frame) => frame.kind === 1);
  const largestWrite = writes.reduce((most, write) => Math.max(most, write.payload.length), 0);
  let grids: Map<number, string[]>;
  try {
    grids = replayGrids(FX_BIN, tapePath, framesRoot);
  } catch (err) {
    // fx's terminal engine refuses one synchronized update over 1 MiB, so a
    // frame that large leaves no screens to check; its size is the fact.
    return { shown: false, hidden: -1, first_hidden: `replay refused: ${String(err).slice(0, 200)}`, largest_write: largestWrite };
  }
  let shown = false;
  let ended = false;
  let hidden = 0;
  let firstHidden = "";
  let blankBottom = 0;
  let firstBlankBottom = "";
  let largest = 0;
  let screenBefore = "";
  const frames = endedFrames(outputEvents(records));
  const straddled = frames.filter((frame) => frame.straddled).length;
  // The screen after a write shows the last frame that the write ended.
  const lastFrameOf = new Map(frames.map((frame) => [frame.record, frame]));
  for (const write of records) {
    if (write.kind !== 1) continue;
    largest = Math.max(largest, write.payload.length);
    const grid = grids.get(write.index) ?? [];
    const screen = `${replayedCursor(framesRoot, write.index)}\n${grid.join("\n")}`;
    // A write that changes no cell and leaves the cursor where it found it,
    // such as fx's cursor probe (`cursor_probe.queryBytes`), paints nothing,
    // so it ends no frame.
    const paintsNothing = screen === screenBefore;
    screenBefore = screen;
    const frame = lastFrameOf.get(write.index);
    if (!frame) continue;
    // The rest of a frame that straddled a resize was planned for the old
    // size, so its end is not checked; the resize's replay, a later reset
    // frame, must show the live view.
    if (frame.straddled) continue;
    if (paintsNothing) continue;
    // A cut frame's cleanup ends no frame: the frame after it is the one
    // that must show the live view.
    if (frame.cleanup) continue;
    if (grid.some((row) => row.includes(DONE))) ended = true;
    // Ctrl+O's transcript view covers the live view on purpose.
    if (grid.some((row) => row.includes(TRANSCRIPT_VIEW_HINT))) continue;
    const hasPrompt = grid.some((row) => row.trimEnd() === promptRow);
    if (hasPrompt) shown = true;
    else if (shown && !ended) {
      hidden++;
      if (!firstHidden) firstHidden = grid.filter((row) => row.trim()).slice(-6).join(" | ");
    }
    // The history fills the screen, so the footer's last row is the
    // screen's: a blank row there is the footer raised over nothing.
    if (shown && !ended && grid.length > 0 && grid[grid.length - 1]!.trim() === "") {
      blankBottom++;
      if (!firstBlankBottom) firstBlankBottom = grid.filter((row) => row.trim()).slice(-6).join(" | ");
    }
  }
  return { shown, hidden, first_hidden: firstHidden, blank_bottom: blankBottom, first_blank_bottom: firstBlankBottom, largest_write: largest, straddled };
}

/// Escape sequences, which paint no character: CSI, OSC, and two-byte ones.
const ESCAPE_SEQUENCE = /\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[ -~]/g;

/// What fx wrote after it read `key`, from its tape: the catch-up rows of
/// the first frame after the read that paints a character, the frame that
/// shows the key, and of the frames after it. A cursor probe paints
/// nothing, so it is no such frame. A catch-up row is a history row older
/// than any a screen of `screenRows` rows can show, which only the fill
/// writes, into scrollback (`tests/tla/flow_ledger/FlowLedger.tla`
/// KeyBeforeSlices).
export function keyFrameFacts(tapePath: string, key: string, lines: number, screenRows: number) {
  const records = readTapeFrames(tapePath, { ignoreTruncatedTail: true });
  const read = records.findIndex((record) => record.kind === STDIN_RECORD && record.payload.includes(key));
  const written = read === -1 ? "" : records.slice(read + 1).filter((record) => record.kind === 1).map((record) => record.payload.toString("latin1")).join("");
  const oldestOnScreen = lines - screenRows + 1;
  const catchUpRows = (bytes: string) =>
    [...bytes.matchAll(/history line (\d{5})/g)].filter((match) => Number(match[1]) < oldestOnScreen).length;
  for (let start = written.indexOf(SYNC_START); start !== -1; start = written.indexOf(SYNC_START, start + 1)) {
    const end = written.indexOf(SYNC_END, start);
    if (end === -1) break;
    const frame = written.slice(start, end + SYNC_END.length);
    const painted = frame.replace(ESCAPE_SEQUENCE, "");
    if (painted.trim() === "") continue;
    return {
      key_read: true,
      key_frame_shows_key: painted.includes(key),
      key_frame_catch_up_rows: catchUpRows(frame),
      catch_up_rows_after: catchUpRows(written.slice(end + SYNC_END.length)),
    };
  }
  return { key_read: read !== -1, key_frame_shows_key: false, key_frame_catch_up_rows: 0, catch_up_rows_after: 0 };
}

/// Where `fx replay --frames-dir` left the cursor after tape record `index`.
function replayedCursor(framesRoot: string, index: number): string {
  const facts = JSON.parse(readFileSync(join(framesRoot, "frames", `${String(index).padStart(4, "0")}.json`), "utf8"));
  return JSON.stringify(facts.cursor);
}

/// OSC 9;4 progress reports fx wrote between `from` and `to` (ms since the
/// epoch), from its tape: the header holds the start time, and each frame the
/// time since the one before it.
export function progressSent(tapePath: string, from: number, to: number): number {
  const start = Number(readFileSync(tapePath).readBigInt64LE(9));
  const records = readTapeFrames(tapePath, { ignoreTruncatedTail: true });
  const timeOf = new Map<number, number>();
  let at = start;
  for (const record of records) {
    at += record.deltaMs;
    timeOf.set(record.index, at);
  }
  // A report counts at the time of the write that finished it, when the
  // terminal had all of it.
  return outputEvents(records).filter((event) => {
    if (event.type !== "mark" || event.mark !== "progress") return false;
    const time = timeOf.get(event.record)!;
    return time >= from && time <= to;
  }).length;
}

export async function resumeWithLiveTurn(scenario: Scenario) {
  const prompt = scenario.prompt ?? PROMPT;
  const root = mkdtempSync(join(tmpdir(), "fx-resume-fill-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  writeFileSync(join(workspace, "a.txt"), "alpha\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false }));
  const history = Array.from({ length: scenario.lines }, (_, i) => `history line ${String(i + 1).padStart(5, "0")} ${LINE_FILL}`);
  const bin = scenario.bin ?? FX_BIN;
  const hold = heldFakeGatewayFinalText();
  let seeding = true;
  let steps = 0;
  let held = false;
  let terminalRefused: () => void = () => {};
  const refused = new Promise<void>((resolve) => { terminalRefused = resolve; });
  const gateway = startDynamicFakeGateway((raw) => {
    if (seeding) {
      if (!raw.includes('"seed-read"')) return fakeGatewayToolCall("seed-read", "read_file", { path: "seed-notes.txt" });
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: `${history.join("\n")}\nSEED_DONE` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    steps++;
    if (steps === 1) {
      const toolCall = () => scenario.tool === "storm"
        ? fakeShellRun("storm", "i=0; while [ $i -lt 300 ]; do i=$((i+1)); echo storm $i; sleep 0.005; done")
        : fakeGatewayToolCall("read_a", "read_file", { path: "a.txt" });
      if (scenario.toolWhileStopped) return refused.then(toolCall);
      return toolCall();
    }
    if (steps === 2) {
      held = true;
      return hold.response;
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_2", delta: DONE },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 8_000_000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root, TERM: "xterm-256color",
    AI_GATEWAY_API_KEY: "fake-resume-fill-key", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "full-access",
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  const tracePath = join(root, "resume.trace");
  const tapePath = join(root, "resume.fxtape");
  const stderrPath = join(root, "resume.stderr");
  const holdHistoryFill =
    scenario.holdFill ??
    (scenario.send !== "launch" ||
      scenario.duringFill !== undefined ||
      (scenario.stopReader !== undefined && scenario.replyWhileStopped === undefined) ||
      scenario.escThenSecond === true ||
      scenario.escOnly === true);
  const fillReleasePath = holdHistoryFill ? join(root, "history-fill.release") : undefined;
  const releaseFill = () => {
    if (fillReleasePath !== undefined && !existsSync(fillReleasePath)) {
      writeFileSync(fillReleasePath, "go\n");
    }
  };
  writeFileSync(tracePath, "");
  let terminal: TmuxSession | undefined;
  let passed = false;
  try {
    const seed = bunSpawnFx(["ask", "--json", "--auto", "Seed one turn."], { bin, cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const [code, out] = await Promise.all([seed.exited, new Response(seed.stdout).text()]);
    if (code !== 0) throw new Error(`Seeding the session exited with ${code}.`);
    seeding = false;
    const sessionId = JSON.parse(out).session_id;
    const traceScopes = process.env.FX_RESUME_FILL_TRACE_SCOPES ?? `scroll,input,session${scenario.busyTerminal ? ",frame_commit,terminal" : ""}${scenario.textWhileStopped ? ",transcript" : ""}${scenario.clearAfterRecovery ? ",native_clear" : ""}${scenario.progressWhileStopped && !scenario.busyTerminal ? ",terminal" : ""}${scenario.replyWhileStopped !== undefined ? ",agent" : ""}${scenario.heldRedraw?.suspend ? ",app" : ""}`;
    const terminalEnv = {
      ...env,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: traceScopes,
      // A terminal that shows OSC 9;4 progress (`terminal_progress.supportedFor`).
      ...(scenario.progressWhileStopped || scenario.heldRedraw?.progressReports ? { WT_SESSION: "fx-resume-fill" } : {}),
      FX_RECORD: tapePath,
      ...(scenario.typedKey !== undefined ? { FX_RECORD_INPUT: "1" } : {}),
      ...(scenario.sliceBytes !== undefined ? { FX_TEST_HISTORY_SLICE_BYTES: String(scenario.sliceBytes) } : {}),
      ...(fillReleasePath !== undefined ? { FX_TEST_HISTORY_FILL_RELEASE: fillReleasePath } : {}),
    };
    const args = scenario.send === "picker"
      ? " -r"
      : ` --resume ${shellQuote(sessionId)}${scenario.send === "launch" ? ` ${shellQuote(prompt)}` : ""}`;
    const relayFolder = join(root, "relay");
    let relay = "";
    if (scenario.heldRedraw) {
      const python = Bun.which("python3");
      if (!scenario.busyTerminal || python === null) throw new Error("heldRedraw needs busyTerminal and python3.");
      mkdirSync(relayFolder);
      relay = `${shellQuote(python)} -c ${shellQuote(READ_HOLDING_RELAY)} ${shellQuote(relayFolder)} ${scenario.heldRedraw.suspend ? "--job-control " : ""}`;
    }
    const launcher = scenario.busyTerminal ? `${relay}/usr/bin/perl -e ${shellQuote(NONBLOCKING_TTY)} ` : "";
    const command = `/usr/bin/env -i ${Object.entries(terminalEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${launcher}${shellQuote(bin)}${args}`;
    const socketName = `fx-resume-fill-${process.pid}-${++socketCounter}-${Date.now()}`;
    const cols = scenario.cols ?? 100;
    // Each history line wraps to at most this many rows, which tmux's history
    // must keep: the row's indent of 2 and a word that does not fit take
    // columns from each row. At 100 columns it is 5.
    const longestWord = Math.max(...history[0]!.split(" ").map((word) => word.length));
    const rowsPerLine = Math.ceil(history[0]!.length / Math.max(cols - 2 - (longestWord - 1), 1)) + 1;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true, socketName,
      width: cols, height: SCREEN_ROWS, startupWaitMs: 0, minimumHistoryLines: scenario.lines * rowsPerLine + 5000, stderrPath,
    });
    const trace = () => readFileSync(tracePath, "utf8");
    if (scenario.send === "picker") {
      await terminal.waitForText("Seed one turn.", TIMEOUT);
      await terminal.sendKeys("Enter");
      // The picker's own frames commit at offset 0; wait for the session's.
      await waitFor(() => /transcript_transition_commit state=stable start=\d+ visual_offset=[1-9]/.test(trace()), "the opened session's first frame", TIMEOUT);
    }
    if (scenario.send !== "launch") {
      await terminal.waitForComposer(TIMEOUT);
      // The prompt must land while the history is still owed.
      if (historyWritten(trace())) throw new Error("The history was written before the prompt could land in it.");
      await terminal.sendText(prompt);
      await waitFor(() => trace().includes("event=pending_prompt_adopted"), "the typed prompt to land while history is owed", TIMEOUT);
      if (!scenario.holdFill && scenario.duringFill === undefined && scenario.stopReader === undefined && !scenario.escThenSecond && !scenario.escOnly) {
        releaseFill();
      }
    }
    const session = terminal;
    let light = false;
    await scenario.duringFill?.(terminal, trace, {
      switchTheme: () => {
        light = !light;
        const tmux = (args: string[], input?: Buffer) =>
          session.run(args, { input, stdio: ["pipe", "pipe", "pipe"] });
        tmux(["set-option", "-p", "-t", session.name, "window-style", light ? "bg=#ffffff" : "bg=#000000"]);
        const buffer = `${session.name}-theme`;
        tmux(["load-buffer", "-b", buffer, "-"], Buffer.from(light ? "\x1b[?997;2n" : "\x1b[?997;1n"));
        tmux(["paste-buffer", ...tmuxRawPasteFlags(), "-d", "-b", buffer, "-t", session.name]);
      },
      releaseFill,
    });
    if (scenario.stopReader === undefined && !scenario.escThenSecond && !scenario.escOnly) {
      releaseFill();
    }
    let heldRedraw: { resets_cut: number; frames_while_owed: number; progress_reports: number; held_seconds: number; cpu_seconds: number } | undefined;
    if (scenario.heldRedraw) {
      requireTerminalScope(traceScopes);
      const heldFile = join(relayFolder, "held");
      const exitFile = join(relayFolder, "exit");
      await terminal.waitForComposer(TIMEOUT);
      // The relay writes its own process id last, after fx's.
      const relayPidFile = join(relayFolder, "relay.pid");
      await waitFor(() => existsSync(relayPidFile) && readFileSync(relayPidFile, "utf8") !== "", "the relay to start fx", TIMEOUT);
      const fxPid = Number(readFileSync(join(relayFolder, "fx.pid"), "utf8"));
      const relayPid = Number(readFileSync(relayPidFile, "utf8"));
      // A fill frame cut while nothing reads would hold every later frame,
      // the resize's redraw included, so the relay stops reading once every
      // history row is written and fx owes the terminal nothing.
      await waitFor(() => historyWritten(trace()), "every history row written before the relay stops reading", TIMEOUT);
      process.kill(relayPid, "SIGUSR1");
      await waitFor(() => existsSync(heldFile), "the relay to stop reading", TIMEOUT);
      const beforeResize = trace().length;
      await terminal.resizeWindow(90, 36);
      // fx finishes building the cut redraw after it owes the tail, and the
      // redraw's commit follows; the time it reads nothing starts there.
      const redrawCommitted = () => {
        const since = trace().slice(beforeResize);
        const owedAt = since.indexOf("[terminal] frame owed bytes=");
        return owedFrameTails(since).resets_cut > 0 && since.indexOf("transcript_transition_commit", owedAt) !== -1;
      };
      await waitFor(redrawCommitted, "the resize's redraw, cut with its tail owed, and its commit", TIMEOUT);
      const cutAt = trace().length;
      const cpuBefore = cpuSeconds(fxPid);
      const heldFrom = performance.now();
      const sinceCut = () => trace().slice(cutAt);
      if (scenario.heldRedraw.suspend) {
        // `ps` shows a stopped process's state with a T.
        const stopped = () => execFileSync("ps", ["-o", "stat=", "-p", String(fxPid)], { encoding: "utf8", timeout: 10_000 }).trim().startsWith("T");
        const resumeTraced = (since: string) => since.includes("event=job_control_resume_redraw");
        const owedAtSuspend = owesTerminal(trace());
        const pressed = performance.now();
        await terminal.sendKeys("C-z");
        await waitFor(stopped, "fx to stop after Ctrl+Z while the terminal reads nothing", TIMEOUT);
        const secondsToStop = (performance.now() - pressed) / 1000;
        const resumedBeforeContinue = resumeTraced(sinceCut());
        const continuedAt = trace().length;
        const sinceContinue = () => trace().slice(continuedAt);
        process.kill(fxPid, "SIGCONT");
        process.kill(relayPid, "SIGUSR2");
        await waitFor(() => !existsSync(heldFile), "the relay to read again", TIMEOUT);
        await waitFor(() => resumeTraced(sinceContinue()), "fx to redraw once it continues", TIMEOUT);
        const redrawn = () => {
          const since = sinceContinue();
          const drained = since.indexOf("owed bytes drained");
          return drained !== -1 && since.indexOf("transcript_transition_commit", drained) !== -1;
        };
        await waitFor(redrawn, "the owed bytes drained and the redraw committed after the continue", TIMEOUT);
        await terminal.sendKeys("C-c");
        await waitFor(() => sinceContinue().includes("ctrl_c_exit_hint_armed"), "fx to read the first Ctrl+C after the redraw", TIMEOUT);
        await terminal.sendKeys("C-c");
        await waitFor(() => exitStatus(exitFile) !== undefined, "fx to end after the second Ctrl+C", TIMEOUT);
        const ended = await terminal.waitForSessionEnd(TIMEOUT);
        if (ended) terminal = undefined;
        passed = ended;
        return {
          suspend: {
            owed_at_suspend: owedAtSuspend,
            seconds_to_stop: secondsToStop,
            resumed_before_continue: resumedBeforeContinue,
            ended,
            status: exitStatus(exitFile),
            stderr: readFileSync(stderrPath, "utf8"),
          },
        };
      }
      if (scenario.heldRedraw.quit) {
        await terminal.sendKeys("C-c");
        await waitFor(() => sinceCut().includes("ctrl_c_exit_hint_armed"), "fx to read the first Ctrl+C while the terminal reads nothing", TIMEOUT);
        const owedAtQuit = owesTerminal(trace());
        const pressed = performance.now();
        await terminal.sendKeys("C-c");
        await waitFor(() => exitStatus(exitFile) !== undefined, "fx to end after the second Ctrl+C", TIMEOUT);
        const secondsToEnd = (performance.now() - pressed) / 1000;
        const ended = await terminal.waitForSessionEnd(TIMEOUT);
        if (ended) terminal = undefined;
        passed = ended;
        return {
          quit: {
            ended,
            owed_at_quit: owedAtQuit,
            status: exitStatus(exitFile),
            seconds_to_end: secondsToEnd,
            stderr: readFileSync(stderrPath, "utf8"),
            frames_while_owed: owedFrameTails(trace()).frames_while_owed,
          },
        };
      }
      const owedReports = () => sinceCut().split("progress owed bytes=").length - 1;
      await waitFor(() => owedReports() >= scenario.heldRedraw!.progressReports!, "progress reports the terminal could not take while it read nothing", TIMEOUT * 4);
      heldRedraw = {
        resets_cut: owedFrameTails(trace().slice(beforeResize)).resets_cut,
        frames_while_owed: owedFrameTails(trace().slice(beforeResize)).frames_while_owed,
        progress_reports: owedReports(),
        held_seconds: (performance.now() - heldFrom) / 1000,
        cpu_seconds: cpuSeconds(fxPid) - cpuBefore,
      };
      process.kill(relayPid, "SIGUSR2");
      await waitFor(() => !existsSync(heldFile), "the relay to read again", TIMEOUT);
    }
    let stop: { cpu_seconds: number; owed_at_stop: boolean; frames_while_stopped: number; frames_taking_nothing: number } | undefined;
    let resumedAt = 0;
    let drainedAt = 0;
    let stoppedTraceEnd = 0;
    let progressWhileStopped: { owed_reports: number; most_owed_progress: number; most_owed_bytes: number } | undefined;
    if (scenario.stopReader !== undefined) {
      const tmux = (args: string[]) => terminal.run(args, { encoding: "utf8" }).trim();
      const serverPid = Number(tmux(["display-message", "-p", "#{pid}"]));
      const fxPid = Number(tmux(["display-message", "-p", "-t", terminal.name, "#{pane_pid}"]));
      const fxTty = tmux(["display-message", "-p", "-t", terminal.name, "#{pane_tty}"]);
      if (scenario.stopReader === "at_start") {
        // Wait until fx has started (past tmux's wait-for launcher) and committed
        // its initial resumed view with owed history before stopping the tmux
        // server, so the pane wrapper does not stall in `tmux wait-for` and the
        // held history is ready to drain into the stopped terminal upon release.
        await waitFor(
          () => existsSync(tapePath) && /transcript_transition_commit state=stable start=\d+ visual_offset=[1-9]/.test(trace()),
          "fx to start with owed history",
          TIMEOUT,
        );
      } else if (scenario.stopReader === "after_turn_starts") {
        await waitFor(() => trace().includes("event=pending_prompt_adopted"), "the turn to start", TIMEOUT);
      }
      if (scenario.replyWhileStopped !== undefined) {
        // The reply's rows must be the live rows of the frame the stop cuts.
        await waitFor(() => held && historyWritten(trace()), "the turn's reply request after every history row", TIMEOUT);
      }
      const before = cpuSeconds(fxPid);
      // Only what fx traces after the stop counts: a refused write or a reply
      // row from before it must not satisfy a wait below.
      const { stoppedAt, atStop } = await stopBusyReader(serverPid, trace, traceScopes);
      const sinceStop = () => trace().slice(stoppedAt);
      try {
        const owedAtStop = !historyWritten(atStop);
        const reply = scenario.replyWhileStopped;
        if (reply !== undefined) hold.send(replyRows(reply, scenario.replyRowText));
        else if (!owedAtStop) throw new Error("The history was written before the reader stopped, so fx had nothing left for the stopped terminal to refuse.");
        else releaseFill();
        const replyText = scenario.replyRowText ?? REPLY_TEXT;
        // The refused write, and the commit of the frame it cut. Frames fx
        // plans from there on, while nothing reads the terminal, count below.
        const refusedAt = await refusalOfStoppedTerminal(trace, stoppedAt, reply === undefined ? undefined : () => hold.send(`${replyText}\n`), TIMEOUT);
        terminalRefused();
        if (scenario.toolWhileStopped) await waitFor(() => held, "the turn's tool rows while the terminal is stopped", TIMEOUT);
        if (scenario.resizeWhileStopped) {
          const { cols, rows } = scenario.resizeWhileStopped;
          // Set the window size directly via TIOCSWINSZ on an O_NONBLOCK fd:
          // `stty` can block waiting for the stopped pty output buffer to drain.
          execFileSync("python3", [
            "-c",
            "import fcntl, os, struct, sys, termios; fd = os.open(sys.argv[1], os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK); fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', int(sys.argv[2]), int(sys.argv[3]), 0, 0)); os.close(fd)",
            fxTty,
            String(rows),
            String(cols),
          ]);
        }
        if (scenario.textWhileStopped !== undefined) {
          hold.send(scenario.textWhileStopped);
          await waitFor(() => sinceStop().includes("assistant tail applied"), "the reply's rows in fx's transcript while the terminal is stopped", TIMEOUT);
        }
        if (scenario.progressWhileStopped) {
          const owedReports = () => trace().slice(refusedAt).split("progress owed bytes=").length - 1;
          await waitFor(() => owedReports() >= scenario.progressWhileStopped!.reports, "progress reports the stopped terminal could not take", TIMEOUT * 4);
        }
        const whileStopped = trace().slice(refusedAt);
        stoppedTraceEnd = trace().length;
        const owedLines = whileStopped.split("\n").filter((row) => row.includes("progress owed bytes="));
        progressWhileStopped = {
          owed_reports: owedLines.length,
          most_owed_progress: Math.max(0, ...owedLines.map((row) => Number(/owed_progress=(\d+)/.exec(row)?.[1] ?? 0))),
          most_owed_bytes: Math.max(0, ...owedLines.map((row) => Number(/owed_total=(\d+)/.exec(row)?.[1] ?? 0))),
        };
        stop = {
          cpu_seconds: cpuSeconds(fxPid) - before,
          owed_at_stop: owedAtStop,
          frames_while_stopped: whileStopped.split("transcript_transition_plan").length - 1,
          // A frame the terminal took nothing of was built for a terminal
          // that could not take bytes: a busy loop.
          frames_taking_nothing: [...whileStopped.matchAll(/wire_frame bytes=\d+ accepted_bytes=0 .*err=WouldBlock/g)].length,
        };
      } finally {
        resumedAt = Date.now();
        process.kill(serverPid, "SIGCONT");
      }
      if (scenario.resizeWhileStopped) {
        // Sync tmux's own pane dimensions with the TIOCSWINSZ size applied
        // while tmux was stopped so tmux renders and scrolls at the same size.
        await terminal.resizeWindow(scenario.resizeWhileStopped.cols, scenario.resizeWhileStopped.rows);
      }
      if (scenario.progressWhileStopped) {
        const sinceResume = () => trace().slice(stoppedTraceEnd);
        await waitFor(() => sinceResume().includes("owed bytes drained"), "the owed bytes to go out once the terminal reads", TIMEOUT);
        const line = sinceResume().split("\n").find((row) => row.includes("owed bytes drained"))!;
        drainedAt = Number(line.split(" ")[0]);
      }
    }
    await waitFor(() => held, "the turn's request");
    if (scenario.escThenSecond || scenario.escOnly) {
      // The first Esc arms the stop and the second stops the turn. Typing
      // before fx reads the second Esc would join it and the first letter
      // into Alt+letter, so wait for fx's own record of the stop. A narrow
      // footer may not show the cue, so the first wait is on fx's record too.
      const stops = () => trace().split("[input] cancel active operation").length - 1;
      const armed = () => trace().split("event=esc_interrupt_armed").length - 1;
      const stopsBefore = stops();
      const armedBefore = armed();
      await terminal.sendKeys("Escape");
      await waitFor(() => armed() > armedBefore, "the first Esc to arm the stop", TIMEOUT);
      await terminal.sendKeys("Escape");
      await waitFor(() => stops() > stopsBefore, "Esc to stop the turn", TIMEOUT);
      await terminal.waitForComposer(TIMEOUT);
      if (scenario.escThenSecond) await terminal.sendText(SECOND);
      releaseFill();
    }
    releaseFill();
    // A turn that Esc stopped with no prompt after it ends on its "Cancelled".
    const turnEnded = (pane: string) => pane.includes(scenario.escOnly ? "Cancelled" : DONE) && turnSettled(pane);
    if (scenario.replyEndsBeforeFill) {
      hold.release(DONE);
      await readPainted(trace, "the reply's end and the turn's end", () => session.capturePane(), turnEnded);
    }
    await waitFor(() => historyWritten(trace()), "every history row in scrollback");
    let keyShown = false;
    if (scenario.busyTerminal) {
      // Keys keep working on the busy terminal.
      await terminal.sendLiteral("z");
      keyShown = await readPainted(trace, "the typed key in the composer", () => session.capturePane(), (pane) => composerContains(pane, "z"), TIMEOUT).then(() => true, () => false);
      await terminal.sendKeys("BSpace");
      await terminal.waitForComposer(TIMEOUT);
    }
    await scenario.afterFill?.(terminal);
    if (!scenario.replyEndsBeforeFill) {
      hold.release(DONE);
      await readPainted(trace, "the reply's end and the turn's end", () => session.capturePane(), turnEnded);
    }
    let nativeClear: { owed_before_clear: number; recovering_at_clear: boolean; checks_after_clear: string[]; recovery_requested: boolean; key_shown: boolean } | undefined;
    if (scenario.clearAfterRecovery) {
      // Once the turn has ended no frame moves the cursor, so the next key's
      // cursor check sees where the clear left it.
      const before = trace();
      const tty = terminal.run(["display-message", "-p", "-t", terminal.name, "#{pane_tty}"], { encoding: "utf8" }).trim();
      writeFileSync(tty, "\x1b[3J\x1b[2J\x1b[H");
      await terminal.sendLiteral("y");
      const after = () => trace().slice(before.length);
      const checks = () => [...after().matchAll(/native_clear_probe (match|mismatch|ignored_after_cut) /g)].map((m) => m[1]!);
      await waitFor(() => checks().length > 0, "fx's cursor check after the clear", TIMEOUT);
      nativeClear = {
        owed_before_clear: partialFrames(before).owed_frames,
        recovering_at_clear: before.lastIndexOf("transcript_transition_commit state=recovering") > before.lastIndexOf("transcript_transition_commit state=stable"),
        checks_after_clear: checks(),
        recovery_requested: after().includes("native_clear_recovery_requested"),
        key_shown: await readPainted(trace, "the key after the clear in the composer", () => session.capturePane(), (pane) => composerContains(pane, "y"), TIMEOUT).then(() => true, () => false),
      };
    }
    const cursorVisible = () =>
      session.run(["display-message", "-p", "-t", session.name, "#{cursor_flag}"], { encoding: "utf8" }).trim() === "1";
    let cursorVisibleBefore = false;
    let cursorVisibleAfter = false;
    const { value: scrollback, trace: settledTrace } = await readPainted(
      trace,
      "the scrollback",
      async () => {
        cursorVisibleBefore = cursorVisible();
        const value = await session.captureFullScrollback();
        cursorVisibleAfter = cursorVisible();
        return value;
      },
      undefined,
      TIMEOUT * 2,
      (before, after) => {
        const visible = cursorVisibleBefore && cursorVisibleAfter;
        if (settledScrollbackRead(before, after, visible)) return null;
        if (!historyWritten(before)) return "fx still had history catch-up pending";
        if (after.slice(before.length).includes("transcript_transition_commit state=")) return "a new frame committed while tmux answered";
        return `tmux cursor stayed hidden (cursor_flag before=${cursorVisibleBefore ? 1 : 0} after=${cursorVisibleAfter ? 1 : 0})`;
      },
    );
    if (process.env.FX_RESUME_FILL_KEEP) writeFileSync(join(root, "scrollback.txt"), scrollback);
    await terminal.kill();
    terminal = undefined;
    const frames = frameFacts(tapePath, join(root, "frames"), `┃ ${prompt}`);
    const progress = progressWhileStopped && {
      ...progressWhileStopped,
      // The progress reports the terminal got from the moment it read again
      // until fx owed it nothing.
      sent_after_resume: progressSent(tapePath, resumedAt, drainedAt),
    };
    const stderr = readFileSync(stderrPath, "utf8");
    if (stderr !== "") throw new Error(`fx wrote to stderr: ${stderr.slice(0, 400)}`);
    passed = true;
    return {
      scrollback: scrollbackFacts(scrollback, scenario.lines),
      scrollback_text: scrollback,
      reply: scenario.replyWhileStopped === undefined ? undefined : scrollbackFacts(scrollback, scenario.replyWhileStopped, REPLY_ROW),
      reply_damaged: scenario.replyWhileStopped === undefined ? undefined : damagedReplyRows(scrollback, scenario.replyWhileStopped, scenario.replyRowText),
      prompt_rows: scrollback.split("\n").filter((row) => row.trimEnd() === `┃ ${prompt}`).length,
      // Each time fx's response-language check dropped the reply and asked
      // again; the gateway answers a second request with its final text only.
      language_retries: (settledTrace.match(/response_language_mismatch/g) ?? []).length,
      second_rows: scrollback.split("\n").filter((row) => row.trimEnd() === `┃ ${SECOND}`).length,
      // Each rewrite of an entry during the fill that kept the anchor and the
      // rows the fill still owed: a forced rewrite keeps them, and Esc's
      // "Cancelled", which settles its own pinned line in the live view,
      // preserves the anchor.
      anchor_kept_rewrites: (settledTrace.match(/transcript_anchor_(live_rewrite_keeps_owed_rows|structured_rewrite_preserve) /g) ?? []).length,
      frames,
      partial_frames: partialFrames(settledTrace),
      reset_frames: resetFrames(settledTrace),
      owed_tails: owedFrameTails(settledTrace),
      key_shown: keyShown,
      key_frame: scenario.typedKey === undefined ? undefined : keyFrameFacts(tapePath, scenario.typedKey, scenario.lines, SCREEN_ROWS),
      held_redraw: heldRedraw,
      stop,
      native_clear: nativeClear,
      progress,
    };
  } finally {
    releaseFill();
    if (!passed) {
      if (terminal) writeFileSync(join(root, "failure.pane.txt"), await terminal.capturePane());
      console.error(`resume fill evidence kept: ${root}; steps=${steps} held=${held}`);
    }
    hold.dispose();
    await terminal?.kill();
    gateway.stop();
    if (passed && !process.env.FX_RESUME_FILL_KEEP) rmSync(root, { recursive: true, force: true });
    else if (passed) console.error(`resume fill evidence kept: ${root}`);
  }
}

/// Resizes the terminal narrow and wide and back, and after each resize
/// times how long a typed key takes to show in the composer.
export async function measureResizes(terminal: TmuxSession, sizes: Array<[number, number]>) {
  const keyMs: number[] = [];
  for (const [width, height] of sizes) {
    const start = performance.now();
    await terminal.resizeWindow(width, height);
    await terminal.sendLiteral("z");
    while (!composerContains(await terminal.capturePane(), "z")) {
      if (performance.now() - start > TIMEOUT * 2) throw new Error(`The key after a resize to ${width}x${height} never showed.`);
      await Bun.sleep(5);
    }
    keyMs.push(Math.round(performance.now() - start));
    await terminal.sendKeys("BSpace");
    await terminal.waitForComposer(TIMEOUT);
  }
  const sorted = [...keyMs].sort((a, b) => a - b);
  return { key_ms: keyMs, key_p50: sorted[Math.floor(sorted.length / 2)], key_max: sorted.at(-1) };
}

