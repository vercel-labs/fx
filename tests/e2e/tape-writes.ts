import { Buffer } from "node:buffer";
import { closeSync, existsSync, openSync, readFileSync, readSync } from "node:fs";
import { joinStdout } from "./render-lab/joined-stdout";
import { readWholeStdoutFrames, stdoutFrames, type TapeFrame } from "./render-lab/tape";
import type { TmuxSession } from "./tmux-helpers";

const TAPE_MAGIC = Buffer.from("FXTP\x01", "binary");
/// The magic, the first size (two u16), the start time (i64), and the byte
/// that holds the length of the fx version that follows.
const TAPE_FIXED_HEADER_BYTES = TAPE_MAGIC.length + 2 + 2 + 8 + 1;
const TAPE_LONGEST_HEADER_BYTES = TAPE_FIXED_HEADER_BYTES + 255;

/// The bytes fx has written to the terminal so far, from the tape of a session
/// that still runs: the payloads of its whole stdout frames, joined. A
/// sequence that two writes split is whole here, input and resize frames add
/// nothing, and a frame still half-written is waited for, within `timeoutMs`
/// (`readWholeStdoutFrames`). fx records a write after the terminal takes it,
/// so the newest write can still be missing. A tape whose header fx has not
/// finished writing has no frames yet.
export async function writtenBytes(tapePath: string, timeoutMs: number): Promise<Buffer> {
  if (tapeHeaderStillShort(tapeHeaderBytes(tapePath))) return Buffer.alloc(0);
  return joinedBytes(await readWholeStdoutFrames(tapePath, timeoutMs));
}

/// `writtenBytes`, read again until `holds` takes them, within `timeoutMs`.
/// fx records a write after the terminal takes it, so the screen can show a
/// state before the tape holds the write that drew it (#5947). A test that
/// reads the tape after it saw that state waits here for the bytes it needs,
/// and checks the rest of what it reads, such as a sequence that must not be
/// there, only once they are in. Throws, naming `what`, when the time runs
/// out. A tape fx has not created yet holds nothing.
export async function writtenBytesHolding(
  tapePath: string,
  what: string,
  holds: (bytes: Buffer) => boolean,
  timeoutMs: number,
): Promise<Buffer> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const bytes = existsSync(tapePath) ? await writtenBytes(tapePath, Math.max(1, deadline - Date.now())) : Buffer.alloc(0);
    if (holds(bytes)) return bytes;
    if (Date.now() >= deadline) throw new Error(`the tape ${tapePath} did not hold ${what} within ${timeoutMs} ms`);
    await Bun.sleep(20);
  }
}

/// fx's writes through the echo of `marker`, which this types into the empty
/// composer and then clears. fx records each write after the terminal takes
/// it, in order, so once the tape holds the echo it holds every write fx made
/// before it, such as the one that drew a screen state the test saw. A check
/// for bytes that must not be there reads these when no bytes of its own
/// mark the write it needs, such as a reply that streams in word by word.
export async function writtenBytesThroughEcho(session: TmuxSession, tapePath: string, marker: string, timeoutMs: number): Promise<Buffer> {
  await session.sendLiteral(marker);
  const bytes = await writtenBytesHolding(tapePath, `the echo of ${marker}`, (written) => written.includes(Buffer.from(marker)), timeoutMs);
  await session.sendKeys("C-u");
  await session.waitForPane((pane) => !pane.includes(marker), timeoutMs);
  return bytes;
}

/// `writtenBytes` once the tape has not grown for `quietMs`, within
/// `timeoutMs`, for a check of writes that no later write of fx's marks,
/// such as a count of screen clears while an approval owns the keys, or of
/// queries while fx sits idle. fx records a write after the terminal takes
/// it, so a single read can stop before a write the screen already shows
/// (FXC-4465). When the tape never goes quiet, it gives what the tape holds
/// at the time limit.
export async function writtenBytesWhenQuiet(tapePath: string, timeoutMs: number, quietMs = 300): Promise<Buffer> {
  const deadline = Date.now() + timeoutMs;
  const read = () => writtenBytesHolding(tapePath, "a write", (written) => written.length > 0, Math.max(1, deadline - Date.now()));
  let bytes = await read();
  let quietSince = Date.now();
  while (Date.now() - quietSince < quietMs && Date.now() < deadline) {
    await Bun.sleep(25);
    const next = await read();
    if (next.length !== bytes.length) quietSince = Date.now();
    bytes = next;
  }
  return bytes;
}

/// `writtenBytes` for the tape of a session that has ended.
export function writtenBytesAfterExit(tapePath: string): Buffer {
  return joinedBytes(stdoutFrames(tapePath));
}

/// Whether the tape of a session that has ended holds `text`: in fx's stdout
/// writes joined, so a text that two writes split is found, or anywhere in the
/// file, so a frame of another kind, such as recorded input, counts too. The
/// file alone has a frame header between two writes (FXC-4196).
export function tapeHoldsText(tapePath: string, text: string): boolean {
  const bytes = Buffer.from(text, "utf8");
  return writtenBytesAfterExit(tapePath).includes(bytes) || readFileSync(tapePath).includes(bytes);
}

/// The stdout writes of `frames`, joined by the one rule the tape checks
/// share (`joinStdout`).
function joinedBytes(frames: TapeFrame[]): Buffer {
  return Buffer.from(joinStdout(frames).text, "binary");
}

/// Whether `bytes`, the start of a tape, are a header that fx is still
/// writing. fx creates the tape, then writes its fixed header and its version
/// in two more writes (`src/core/workspace/record_tape.zig`), so a read in
/// between finds fewer bytes than the header holds. Bytes that differ from
/// the magic are a bad tape, not a header still being written.
function tapeHeaderStillShort(bytes: Buffer): boolean {
  const magicSoFar = bytes.subarray(0, TAPE_MAGIC.length);
  if (!magicSoFar.equals(TAPE_MAGIC.subarray(0, magicSoFar.length))) return false;
  if (bytes.length < TAPE_FIXED_HEADER_BYTES) return true;
  return bytes.length < TAPE_FIXED_HEADER_BYTES + bytes.readUInt8(TAPE_FIXED_HEADER_BYTES - 1);
}

function tapeHeaderBytes(tapePath: string): Buffer {
  const fd = openSync(tapePath, "r");
  try {
    const bytes = Buffer.alloc(TAPE_LONGEST_HEADER_BYTES);
    return bytes.subarray(0, readSync(fd, bytes, 0, bytes.length, 0));
  } finally {
    closeSync(fd);
  }
}
