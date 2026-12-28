// The TUI on a real terminal: the built fx in a tmux pane of the run's own
// tmux server. Input goes in as raw bytes, one chunk per write, and each chunk
// must reach fx as a read of its own before the next one goes in: the driver
// waits until fx's own tape (FX_RECORD_INPUT) holds it. A resize waits until
// fx recorded the new size.
import { Buffer } from "node:buffer";
import { readFileSync } from "node:fs";
import { TmuxSession, shellQuote } from "../../tmux-helpers";
import { RESIZE, STDIN, STDOUT, joined, screenOf, tapeFrames, type Screen } from "./screen";
import type { Run } from "./run";

export const WAIT_MS = 15_000;

/// What the shell prints, with fx's exit status, once fx exits.
const EXITED = "FX_EXITED=";

export async function until(check: () => boolean, what: string, timeoutMs = WAIT_MS, pollMs = 20): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`timed out after ${timeoutMs} ms waiting for ${what}`);
    await Bun.sleep(pollMs);
  }
}

export class Tui {
  private constructor(readonly session: TmuxSession, readonly run: Run) {}

  /// Starts `bin` (with `args`) at `cols` by `rows` and waits for its
  /// composer. A shell runs fx and stays after it exits, as a person's shell
  /// does, so a case can read the terminal fx gave back.
  static async start(run: Run, opts: { bin: string; cols: number; rows: number; env: Record<string, string | undefined>; args?: string[] }): Promise<Tui> {
    const fx = [shellQuote(opts.bin), ...(opts.args ?? []).map(shellQuote)].join(" ");
    const cmd = `/bin/sh -c ${shellQuote(`${fx}; printf '${EXITED}%s\\n' "$?"; exec sleep 3600`)}`;
    const session = await TmuxSession.create({
      cmd,
      cwd: run.workspace,
      env: opts.env,
      width: opts.cols,
      height: opts.rows,
      isolated: true,
      stderrPath: run.stderr,
    });
    const tui = new Tui(session, run);
    try {
      await session.waitForComposer(WAIT_MS);
    } catch (err) {
      await session.kill();
      throw err;
    }
    return tui;
  }

  frames() {
    return tapeFrames(this.run.tape);
  }

  stdin(): Buffer {
    return joined(this.frames(), STDIN);
  }

  stdoutBytes(): number {
    return joined(this.frames(), STDOUT).length;
  }

  /// Writes `chunk` to the terminal in one write and waits until fx read it.
  /// Returns when fx read its last byte, in tape milliseconds.
  async write(chunk: Uint8Array | string, pollMs = 20): Promise<number> {
    const bytes = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : Buffer.from(chunk);
    if (bytes.length === 0) return NaN;
    const before = this.stdin().length;
    const hex = [...bytes].map((byte) => byte.toString(16).padStart(2, "0"));
    this.session.run(["send-keys", "-t", this.session.name, "-H", ...hex], { stdio: "pipe" });
    await until(() => this.stdin().subarray(before).includes(bytes), `fx to read ${JSON.stringify(bytes.toString("latin1"))}`, WAIT_MS, pollMs);
    let elapsed = 0;
    let readAt = NaN;
    let read = 0;
    for (const frame of this.frames()) {
      elapsed += frame.deltaMs;
      if (frame.kind !== STDIN) continue;
      read += frame.payload.length;
      if (read >= before + bytes.length && Number.isNaN(readAt)) readAt = elapsed;
    }
    return readAt;
  }

  /// Writes `bytes` cut before each index in `cuts`, one read per piece, and
  /// returns when fx read each piece. `pollMs` 1 keeps the pieces of an escape
  /// sequence inside fx's 30 ms escape timeout.
  async writeCut(bytes: Uint8Array | string, cuts: readonly number[], pollMs = 20): Promise<number[]> {
    const all = typeof bytes === "string" ? Buffer.from(bytes, "utf8") : Buffer.from(bytes);
    const points = [...new Set(cuts)].filter((cut) => cut > 0 && cut < all.length).sort((a, b) => a - b);
    const times: number[] = [];
    let from = 0;
    for (const cut of [...points, all.length]) {
      times.push(await this.write(all.subarray(from, cut), pollMs));
      from = cut;
    }
    return times;
  }

  /// Resizes the terminal and waits until fx recorded the new size.
  async resize(cols: number, rows: number): Promise<void> {
    this.resizeNow(cols, rows);
    await this.resized(cols, rows);
  }

  /// Resizes the terminal without waiting for fx, as a terminal does while it
  /// still sends input.
  resizeNow(cols: number, rows: number): void {
    this.session.run(["resize-window", "-t", this.session.name, "-x", String(cols), "-y", String(rows)], { stdio: "pipe" });
  }

  /// Waits until fx recorded the size `cols` by `rows`.
  async resized(cols: number, rows: number): Promise<void> {
    await until(() => {
      const last = this.frames().filter((frame) => frame.kind === RESIZE).at(-1);
      return last !== undefined && last.payload.readUInt16LE(0) === cols && last.payload.readUInt16LE(2) === rows;
    }, `fx to take the size ${cols}x${rows}`);
  }

  /// Waits until fx wrote nothing for `quietMs`.
  async settle(quietMs = 400, timeoutMs = WAIT_MS): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    let size = this.stdoutBytes();
    let since = Date.now();
    while (Date.now() - since < quietMs) {
      if (Date.now() > deadline) throw new Error(`fx kept writing for ${timeoutMs} ms`);
      await Bun.sleep(25);
      const now = this.stdoutBytes();
      if (now !== size) {
        size = now;
        since = Date.now();
      }
    }
  }

  async waitForText(text: string | RegExp, timeoutMs = WAIT_MS): Promise<void> {
    await this.session.waitForText(text, timeoutMs);
  }

  async submit(text: string): Promise<void> {
    await this.write(text);
    await this.write("\r");
  }

  /// The composer's rows: the rows that start with its bar, below the last
  /// row that is not one, in the footer at the bottom of the screen.
  composer(): string[] {
    const rows = this.screen().lines.map((line) => line.text);
    const status = rows.findLastIndex((row) => row.length > 0 && !row.startsWith("┃"));
    let end = status;
    while (end > 0 && !rows[end - 1]!.startsWith("┃")) end -= 1;
    let start = end;
    while (start > 0 && rows[start - 1]!.startsWith("┃")) start -= 1;
    return rows.slice(start, end);
  }

  /// The screen now, from fx's tape.
  screen(): Screen {
    return screenOf(this.run.tape);
  }

  async scrollback(): Promise<string> {
    return this.session.captureFullScrollback();
  }

  /// fx's own pid: the child of the shell that runs it.
  pid(): number {
    const shell = this.session.processPid();
    const children = readFileSync(`/proc/${shell}/task/${shell}/children`, "utf8").trim().split(/\s+/).filter(Boolean).map(Number);
    if (children.length !== 1) throw new Error(`the shell ${shell} runs ${children.length} children, not fx alone`);
    return children[0]!;
  }

  /// Ends fx as a person does, with Ctrl+C twice, and returns its exit status.
  /// A busy fx can read the second press after its exit hint timed out, so a
  /// person presses twice again.
  async exit(timeoutMs = WAIT_MS): Promise<number> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      await this.write("\x03");
      // The first Ctrl+C draws its exit hint; a narrow screen wraps its words.
      await this.settle(250, Math.max(1_000, deadline - Date.now()));
      this.session.run(["send-keys", "-t", this.session.name, "-H", "03"], { stdio: "pipe" });
      try {
        return await this.exited(Math.min(5_000, Math.max(1_000, deadline - Date.now())));
      } catch (error) {
        if (Date.now() > deadline) throw error;
      }
    }
  }

  /// Waits until fx exited and returns its exit status.
  async exited(timeoutMs = WAIT_MS): Promise<number> {
    let status = NaN;
    await until(() => {
      const match = this.session.run(["capture-pane", "-p", "-J", "-t", this.session.name, "-S", "-"], { encoding: "utf8" }).match(new RegExp(`${EXITED}(\\d+)`));
      if (match) status = Number(match[1]);
      return match !== null;
    }, "fx to exit", timeoutMs);
    return status;
  }

  /// The modes of the terminal as tmux holds them now: after fx exited, what
  /// fx gave back. fx's tape ends before its last restore bytes, so autowrap
  /// and the cursor are read here. tmux 3.5 added `pane_key_mode`, the
  /// extended keys mode, which it never prints empty; an older tmux, such as
  /// the 3.4 on CI's runner, prints nothing for it, so it is left out there.
  terminalModes(): Record<string, string> {
    const names = ["wrap_flag", "cursor_flag", "alternate_on", "mouse_any_flag", "keypad_flag", "keypad_cursor_flag", "insert_flag", "origin_flag", "pane_key_mode"];
    const values = this.session.run(["display-message", "-p", "-t", this.session.name, names.map((name) => `#{${name}}`).join("\t")], { encoding: "utf8" }).trim().split("\t");
    const modes: Record<string, string> = Object.fromEntries(names.map((name, index) => [name, values[index] ?? ""]));
    if (modes.pane_key_mode === "") delete modes.pane_key_mode;
    return modes;
  }

  async kill(): Promise<void> {
    await this.session.kill();
  }
}
