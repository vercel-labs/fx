// What the terminal shows, read through fx's own VT engine: a tape replayed
// with `fx replay --cells` (src/core/cli/cli_replay.zig). The replay always
// uses this checkout's fx, so a case that runs an older or a planted fx still
// reads its screen the same way.
import { Buffer } from "node:buffer";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { bunSpawnFxSync } from "../../fx-spawn";
import { readTapeFrames, type TapeFrame } from "../../render-lab/tape";

export type CellRun = {
  col: number;
  width: number;
  text: string;
  fg?: number | string;
  bg?: number | string;
  bold?: true;
  faint?: true;
  italic?: true;
  underline?: true;
  inverse?: true;
  strikethrough?: true;
  link?: string;
};

export type Line = { text: string; runs: CellRun[] };

export type Screen = {
  cols: number;
  rows: number;
  cursor: { row: number; col: number; visible: boolean };
  modes: {
    alternate_screen: boolean;
    autowrap: boolean;
    bracketed_paste: boolean;
    mouse_tracking: boolean;
    focus_tracking: boolean;
    application_cursor_keys: boolean;
    keyboard_protocol: boolean;
    synchronized_updates: boolean;
  };
  lines: Line[];
};

export const STDOUT = 1;
export const STDIN = 2;
export const RESIZE = 3;

/// The tape's header bytes: magic, size, epoch, and version.
function tapeHeader(bytes: Buffer): Buffer {
  const versionAt = 5 + 2 + 2 + 8;
  return bytes.subarray(0, versionAt + 1 + bytes.readUInt8(versionAt));
}

/// Every whole frame of a tape fx may still be writing.
export function tapeFrames(path: string): TapeFrame[] {
  return readTapeFrames(path, { ignoreTruncatedTail: true });
}

/// A tape with `path`'s header and only `frames`.
export function writeTape(path: string, header: Buffer, frames: readonly TapeFrame[]): void {
  const parts: Buffer[] = [header];
  for (const frame of frames) {
    const head = Buffer.alloc(9);
    head.writeInt32LE(frame.deltaMs, 0);
    head.writeUInt8(frame.kind, 4);
    head.writeUInt32LE(frame.payload.length, 5);
    parts.push(head, frame.payload);
  }
  writeFileSync(path, Buffer.concat(parts));
}

/// A tape header for a terminal of `cols` by `rows`, for bytes a case
/// captured itself.
export function headerFor(cols: number, rows: number): Buffer {
  const version = Buffer.from("corpus");
  const header = Buffer.alloc(5 + 2 + 2 + 8 + 1 + version.length);
  header.write("FXTP\x01", 0, "binary");
  header.writeUInt16LE(cols, 5);
  header.writeUInt16LE(rows, 7);
  header.writeBigInt64LE(0n, 9);
  header.writeUInt8(version.length, 17);
  version.copy(header, 18);
  return header;
}

function replay(tapePath: string, args: string[]): string {
  const result = bunSpawnFxSync(["replay", tapePath, ...args]);
  if (result.exitCode !== 0) {
    throw new Error(`fx replay ${args.join(" ")} exited ${result.exitCode}: ${result.stderr.toString()}`);
  }
  return result.stdout.toString();
}

/// The screen after every whole frame of the tape at `path`.
export function screenOf(path: string): Screen {
  const frames = tapeFrames(path);
  const dir = mkdtempSync(join(tmpdir(), "fx-corpus-screen-"));
  try {
    const copy = join(dir, "whole.fxtape");
    writeTape(copy, tapeHeader(readFileSync(path)), frames);
    return JSON.parse(replay(copy, ["--cells"])) as Screen;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/// The screen after `frames`, under `header`.
export function screenOfFrames(header: Buffer, frames: readonly TapeFrame[]): Screen {
  const dir = mkdtempSync(join(tmpdir(), "fx-corpus-screen-"));
  try {
    const path = join(dir, "frames.fxtape");
    writeTape(path, header, frames);
    return JSON.parse(replay(path, ["--cells"])) as Screen;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/// The text grid after each frame of the tape at `path`, in order.
export function frameGrids(path: string): string[][] {
  const dir = mkdtempSync(join(tmpdir(), "fx-corpus-frames-"));
  try {
    const copy = join(dir, "whole.fxtape");
    writeTape(copy, tapeHeader(readFileSync(path)), tapeFrames(path));
    replay(copy, ["--frames-dir", join(dir, "out")]);
    const framesDir = join(dir, "out", "frames");
    return readdirSync(framesDir)
      .filter((name) => name.endsWith(".grid.txt"))
      .sort()
      .map((name) => readFileSync(join(framesDir, name), "utf8").split("\n").filter((row) => row.length > 0).map((row) => row.slice(1, -1).trimEnd()));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

export function texts(screen: Screen): string[] {
  return screen.lines.map((line) => line.text);
}

/// The rows from the first row that `first` matches to the next row that
/// `last` matches, both included. Throws when either is missing, with the
/// screen.
export function block(screen: Screen, first: (text: string) => boolean, last: (text: string) => boolean): Line[] {
  const start = screen.lines.findIndex((line) => first(line.text));
  const end = start < 0 ? -1 : screen.lines.findIndex((line, index) => index >= start && last(line.text));
  if (start < 0 || end < 0) throw new Error(`block not found on the screen:\n${describe(screen)}`);
  return screen.lines.slice(start, end + 1);
}

export function describe(screen: Screen): string {
  return screen.lines.map((line, index) => `${String(index).padStart(3)} |${line.text}|`).join("\n");
}

/// All bytes of one kind on a tape, joined.
export function joined(frames: readonly TapeFrame[], kind: number): Buffer {
  return Buffer.concat(frames.filter((frame) => frame.kind === kind).map((frame) => frame.payload));
}
