import { Buffer } from "node:buffer";
import { readFileSync } from "node:fs";

export type TapeFrame = {
  index: number;
  deltaMs: number;
  kind: number;
  payload: Buffer;
};

/// Every frame of the tape at `path`. A final frame cut short, as a killed
/// process can leave it, throws unless `ignoreTruncatedTail` is set; then it
/// is left out, as `fx replay` leaves it out.
export function readTapeFrames(path: string, options: { ignoreTruncatedTail?: boolean } = {}): TapeFrame[] {
  const bytes = readFileSync(path);
  const magic = Buffer.from("FXTP\x01", "binary");
  if (!bytes.subarray(0, magic.length).equals(magic)) {
    throw new Error("invalid tape magic");
  }

  let offset = magic.length + 2 + 2 + 8;
  if (offset >= bytes.length) throw new Error("truncated tape header");
  const versionLen = bytes.readUInt8(offset);
  offset += 1 + versionLen;
  if (offset > bytes.length) throw new Error("truncated tape version");

  const frames: TapeFrame[] = [];
  let index = 0;
  while (offset < bytes.length) {
    if (offset + 9 > bytes.length) {
      if (options.ignoreTruncatedTail) break;
      throw new Error(`truncated tape frame header at ${offset}`);
    }
    const deltaMs = bytes.readInt32LE(offset);
    const kind = bytes.readUInt8(offset + 4);
    const len = bytes.readUInt32LE(offset + 5);
    const start = offset + 9;
    const end = start + len;
    if (end > bytes.length) {
      if (options.ignoreTruncatedTail) break;
      throw new Error(`truncated tape frame payload at ${offset}`);
    }
    frames.push({ index: ++index, deltaMs, kind, payload: bytes.subarray(start, end) });
    // A read that stops moving forward throws, so no caller can wait on a
    // loop that never ends.
    if (end <= offset) throw new Error(`tape frame at ${offset} does not move the read forward`);
    offset = end;
  }
  return frames;
}

export function stdoutFrames(path: string): TapeFrame[] {
  return readTapeFrames(path).filter((frame) => frame.kind === 1);
}

/// Every frame of the tape of a session that is still running. fx writes a
/// frame's header and its payload in two writes
/// (`src/core/workspace/record_tape.zig`), so a live read can find the last
/// frame half-written, for as long as fx is kept off the CPU between them.
/// This read waits, within `timeoutMs`, until each frame on the tape is whole,
/// and throws the read's own error past it, or any other error at once. A
/// frame is then counted where it starts: a count taken before an action holds
/// every frame that began before it, so a frame written before the action can
/// never pass for the action's own input or paint. Read a tape after its
/// session ended with `readTapeFrames`.
export async function readWholeTape(path: string, timeoutMs: number): Promise<TapeFrame[]> {
  const deadline = Date.now() + timeoutMs;
  while (true) {
    try {
      return readTapeFrames(path);
    } catch (error) {
      const halfWritten = error instanceof Error && error.message.startsWith("truncated tape frame");
      if (!halfWritten || Date.now() >= deadline) throw error;
    }
    await Bun.sleep(1);
  }
}

/// The stdout frames of a session that is still running, read as
/// `readWholeTape` reads them.
export async function readWholeStdoutFrames(path: string, timeoutMs: number): Promise<TapeFrame[]> {
  return (await readWholeTape(path, timeoutMs)).filter((frame) => frame.kind === 1);
}
