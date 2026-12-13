import { Buffer } from "node:buffer";
import type { TapeFrame } from "./tape";

/// The synchronized update that opens each of fx's frames
/// (`src/ui/render_engine/terminal_diff.zig`).
export const FRAME_COMMIT = "\x1b[?2026h\x1b[?25l";

/// fx's stdout writes on a tape, joined. A write the terminal took only in
/// part leaves the rest to a later write, so a sequence that two writes split
/// reads whole here, and each byte still names the write that holds it
/// (`frameIndexAt`).
export type JoinedStdout = {
  /// The joined bytes, one character for each byte.
  text: string;
  /// The stdout frames, in tape order.
  frames: TapeFrame[];
  /// Where each frame starts in `text`.
  starts: number[];
};

export function joinStdout(frames: TapeFrame[]): JoinedStdout {
  const stdout = frames.filter((frame) => frame.kind === 1);
  const starts: number[] = [];
  let offset = 0;
  for (const frame of stdout) {
    starts.push(offset);
    offset += frame.payload.length;
  }
  return { text: Buffer.concat(stdout.map((frame) => frame.payload)).toString("binary"), frames: stdout, starts };
}

/// The position in `joined.frames` of the frame that holds byte `offset` of
/// `joined.text`.
export function frameIndexAt(joined: JoinedStdout, offset: number): number {
  let low = 0;
  let high = joined.starts.length - 1;
  while (low < high) {
    const middle = (low + high + 1) >> 1;
    if (joined.starts[middle]! <= offset) low = middle;
    else high = middle - 1;
  }
  return low;
}

/// Where each `sequence` starts in `joined.text`, in order, without overlaps.
/// An empty sequence starts everywhere and would never end the search, so it
/// throws.
export function sequenceOffsets(joined: JoinedStdout, sequence: string): number[] {
  if (sequence.length === 0) throw new RangeError("sequenceOffsets needs a sequence of at least one byte");
  const offsets: number[] = [];
  for (let at = joined.text.indexOf(sequence); at >= 0; at = joined.text.indexOf(sequence, at + sequence.length)) {
    offsets.push(at);
  }
  return offsets;
}

/// The terminal size a `tapeBytes` tape names.
export const TAPE_BYTES_COLUMNS = 80;
export const TAPE_BYTES_ROWS = 24;

/// A tape that holds `frames`, as `readTapeFrames` reads one, for a test that
/// checks a tape fx did not write. Each payload is one character for each
/// byte. Its terminal is 80 columns by 24 rows, since `fx replay` refuses a
/// tape with no rows or columns (`src/core/workspace/record_tape.zig`).
export function tapeBytes(frames: { kind: number; payload: string }[]): Buffer {
  const header = Buffer.concat([Buffer.from("FXTP\x01", "binary"), Buffer.alloc(2 + 2 + 8), Buffer.from([0])]);
  header.writeUInt16LE(TAPE_BYTES_COLUMNS, 5);
  header.writeUInt16LE(TAPE_BYTES_ROWS, 7);
  const records = frames.map(({ kind, payload }) => {
    const bytes = Buffer.from(payload, "binary");
    const head = Buffer.alloc(9);
    head.writeUInt8(kind, 4);
    head.writeUInt32LE(bytes.length, 5);
    return Buffer.concat([head, bytes]);
  });
  return Buffer.concat([header, ...records]);
}

/// Where the first frame commit of `joined` ends, or `Infinity` when it has
/// none. A check that starts after the first commit counts from the frames
/// that start at or past this offset, as it did when it read one write at a
/// time and the commit sat whole in one of them.
export function firstFrameCommitEnd(joined: JoinedStdout): number {
  const at = joined.text.indexOf(FRAME_COMMIT);
  return at < 0 ? Infinity : at + FRAME_COMMIT.length;
}
