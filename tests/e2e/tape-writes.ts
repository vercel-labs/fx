import { Buffer } from "node:buffer";
import { readWholeStdoutFrames, stdoutFrames } from "./render-lab/tape";

/// The bytes fx has written to the terminal so far, from the tape of a session
/// that still runs: the payloads of its whole stdout frames, joined. A
/// sequence that two writes split is whole here, input and resize frames add
/// nothing, and a frame still half-written is waited for, within `timeoutMs`
/// (`readWholeStdoutFrames`). fx records a write after the terminal takes it,
/// so the newest write can still be missing.
export async function writtenBytes(tapePath: string, timeoutMs: number): Promise<Buffer> {
  return Buffer.concat((await readWholeStdoutFrames(tapePath, timeoutMs)).map((frame) => frame.payload));
}

/// `writtenBytes` for the tape of a session that has ended.
export function writtenBytesAfterExit(tapePath: string): Buffer {
  return Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload));
}
