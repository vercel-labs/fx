// `fx ask` on a real terminal: the built fx in a tmux pane of the run's own
// tmux server, started by a shell that waits for the case's go, records fx's
// pid and exit status, and can read what fx left unread on the terminal. tmux
// copies every byte fx wrote to a file (pipe-pane), which the case replays
// through fx's VT engine. Stopping the run's own tmux server (SIGSTOP) makes a
// terminal that answers late and reads nothing, as a stopped or slow terminal
// does; nothing else is ever stopped.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runTeardown } from "../../../evals/eval-helpers";
import { TmuxSession, shellQuote, startFakeGateway, type FakeGatewayResponse } from "../../tmux-helpers";
import { NONBLOCKING_TTY, stopBusyReader } from "../../busy-terminal";
import type { Run } from "./run";
import { STDOUT, RESIZE, headerFor, screenOfFrames, type Screen } from "./screen";
import { until, WAIT_MS } from "./tui";

/// What the shell prints after fx ask: the bytes fx left unread, as hex.
const LEFTOVER_READ = `old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d ' \\n'); stty "$old"; printf '\\n__LEFT_[%s]__\\n' "$left"`;
const LEFTOVER = /__LEFT_\[([0-9a-f]*)\]__/;

export type AskOptions = {
  bin: string;
  prompt: string;
  replies: FakeGatewayResponse[];
  cols?: number;
  rows?: number;
  historyLines?: number;
  /// fx ask writes to a terminal that refuses writes while its reader is
  /// stopped, as a terminal another program left non-blocking does.
  nonBlocking?: boolean;
  /// The settings' `ask` permission mode, so a command needs the person's yes.
  askPermission?: boolean;
  scopes?: string;
};

export class Ask {
  private resizes: Array<{ offset: number; cols: number; rows: number }> = [];
  private stopped = false;

  private constructor(
    readonly session: TmuxSession,
    readonly run: Run,
    readonly gateway: ReturnType<typeof startFakeGateway>,
    readonly serverPid: number,
    readonly files: Record<"go" | "exit" | "pid" | "raw" | "modeBefore" | "modeAfter", string>,
    readonly cols: number,
    readonly rows: number,
  ) {}

  static async start(run: Run, opts: AskOptions): Promise<Ask> {
    const files = {
      go: join(run.root, "go"),
      exit: join(run.root, "exit"),
      pid: join(run.root, "fx.pid"),
      raw: join(run.root, "terminal.raw"),
      modeBefore: join(run.root, "stty.before"),
      modeAfter: join(run.root, "stty.after"),
    };
    if (opts.askPermission) writeFileSync(join(run.fxHome, "settings.json"), JSON.stringify({ permission_mode: "ask", sandbox: "none" }));
    const gateway = startFakeGateway(opts.replies);
    const wrapper = opts.nonBlocking ? `/usr/bin/perl -e ${shellQuote(NONBLOCKING_TTY)} ` : "";
    const ask = `${wrapper}${shellQuote(opts.bin)} ask ${shellQuote(opts.prompt)}`;
    // An outside prompt writes to stderr, so then stderr stays on the terminal.
    const stderr = opts.askPermission ? "" : ` 2>${shellQuote(run.stderr)}`;
    const fx = `/bin/sh -c ${shellQuote(`echo $$ > ${shellQuote(files.pid)}; exec ${ask}`)}${stderr}`;
    const wait = `while [ ! -f ${shellQuote(files.go)} ]; do sleep 0.05; done`;
    const script = `${wait}; stty -g > ${shellQuote(files.modeBefore)}; ${fx}; code=$?; stty -g > ${shellQuote(files.modeAfter)}; ${LEFTOVER_READ}; echo "$code" > ${shellQuote(files.exit)}; printf '\\n__FX_EXIT_%s__\\n' "$code"`;
    const env = run.env(gateway, { FX_RECORD: undefined, FX_RECORD_INPUT: undefined, FX_DEBUG_RECORD_SILENT_BANNER: undefined, FX_TRACE_SCOPES: opts.scopes ?? "terminal,frame_commit,ask" });
    if (opts.askPermission) env.FX_PERMISSION_MODE = undefined;
    const cols = opts.cols ?? 80;
    const rows = opts.rows ?? 20;
    let session: TmuxSession | undefined;
    try {
      session = await TmuxSession.create({
        width: cols,
        height: rows,
        cwd: run.workspace,
        isolated: true,
        remainOnExit: true,
        minimumHistoryLines: opts.historyLines ?? 5000,
        env,
        cmd: `/bin/sh -c ${shellQuote(script)}`,
      });
      session.startPaneOutputCapture(files.raw);
      const serverPid = Number(session.run(["display-message", "-p", "#{pid}"], { encoding: "utf8" }).trim());
      return new Ask(session, run, gateway, serverPid, files, cols, rows);
    } catch (err) {
      await runTeardown([
        ["session.kill", async () => { await session?.kill(); }],
        ["gateway.stop", () => gateway.stop()],
      ], true);
      throw err;
    }
  }

  go(): void {
    writeFileSync(this.files.go, "");
  }

  trace(): string {
    return this.run.traceText();
  }

  async fxPid(): Promise<number> {
    let pid = NaN;
    await until(() => {
      if (!existsSync(this.files.pid)) return false;
      pid = Number(readFileSync(this.files.pid, "utf8").trim());
      return Number.isInteger(pid) && pid > 0;
    }, "fx ask's pid");
    return pid;
  }

  /// Stops the run's own tmux server: the terminal reads and answers nothing.
  stopTerminal(): void {
    process.kill(this.serverPid, "SIGSTOP");
    this.stopped = true;
  }

  /// Stops the run's own tmux server once fx ask is busy writing to it and
  /// its trace `scopes` show that (`stopBusyReader`).
  async stopBusyTerminal(scopes: string): Promise<void> {
    await stopBusyReader(this.serverPid, () => this.trace(), scopes);
    this.stopped = true;
  }

  resumeTerminal(): void {
    if (!this.stopped) return;
    this.stopped = false;
    try {
      process.kill(this.serverPid, "SIGCONT");
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== "ESRCH") throw err;
    }
  }

  /// fx ask's exit status. With `marker`, also waits until the shell's line
  /// after fx shows, so tmux holds every byte fx wrote. A terminal that fx
  /// left non-blocking can refuse that line while it is full.
  async exitStatus(timeoutMs = WAIT_MS * 2, marker = true): Promise<number> {
    await until(() => existsSync(this.files.exit) && readFileSync(this.files.exit, "utf8").trim() !== "", "fx ask's exit status", timeoutMs);
    const status = Number(readFileSync(this.files.exit, "utf8").trim());
    if (marker) await this.session.waitForText(`__FX_EXIT_${status}__`, WAIT_MS);
    return status;
  }

  /// Resizes the terminal; the replay applies the size where the copy of
  /// fx's output stood then.
  async resize(cols: number, rows: number): Promise<void> {
    this.resizes.push({ offset: this.raw().length, cols, rows });
    this.session.run(["resize-window", "-t", this.session.name, "-x", String(cols), "-y", String(rows)], { stdio: "pipe" });
  }

  raw(): Buffer {
    return existsSync(this.files.raw) ? readFileSync(this.files.raw) : Buffer.alloc(0);
  }

  /// The screen after every byte the terminal got, through fx's VT engine.
  screen(): Screen {
    const raw = this.raw();
    const frames = [];
    let from = 0;
    for (const resize of this.resizes) {
      frames.push({ index: 0, deltaMs: 0, kind: STDOUT, payload: raw.subarray(from, resize.offset) });
      const size = Buffer.alloc(4);
      size.writeUInt16LE(resize.cols, 0);
      size.writeUInt16LE(resize.rows, 2);
      frames.push({ index: 0, deltaMs: 0, kind: RESIZE, payload: size });
      from = resize.offset;
    }
    frames.push({ index: 0, deltaMs: 0, kind: STDOUT, payload: raw.subarray(from) });
    return screenOfFrames(headerFor(this.cols, this.rows), frames);
  }

  async scrollback(): Promise<string> {
    return this.session.captureFullScrollback();
  }

  leftover(scrollback: string): string | undefined {
    return LEFTOVER.exec(scrollback)?.[1];
  }

  modesMatch(): boolean {
    return readFileSync(this.files.modeBefore, "utf8").trim() === readFileSync(this.files.modeAfter, "utf8").trim();
  }

  async stop(): Promise<void> {
    await runTeardown([
      ["resumeTerminal", () => this.resumeTerminal()],
      ["session.kill", () => this.session.kill()],
      ["gateway.stop", () => this.gateway.stop()],
    ]);
  }
}
