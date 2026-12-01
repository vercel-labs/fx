import { closeSync, constants, openSync, readSync } from "node:fs";

const ELF_MAGIC = 0x7f454c46;
const ELF64_HEADER_BYTES = 64;
const PT_INTERP = 3;

// Whether `binary` loads the libraries in LD_PRELOAD, for tests that inject a
// fault that way. A static Linux binary has no ELF interpreter, so nothing acts
// on LD_PRELOAD: the release builds link fx statically with musl, and there an
// injected fault never happens. macOS binaries always load through dyld.
export function loadsPreloadedLibraries(binary: string): boolean {
  return process.platform !== "linux" || elfHasInterpreter(binary);
}

// Whether the little-endian ELF64 file at `path` names an interpreter. It reads
// only the header and the program header table. A file it can't read that way
// counts as having one, so the fault tests still run there and fail loudly
// instead of hiding. It opens without blocking, so a FIFO is refused at its
// first read instead of waiting for a writer.
export function elfHasInterpreter(path: string): boolean {
  let fd: number;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NONBLOCK);
  } catch {
    return true;
  }
  try {
    const header = Buffer.alloc(ELF64_HEADER_BYTES);
    if (readSync(fd, header, 0, header.length, 0) < header.length) return true;
    if (header.readUInt32BE(0) !== ELF_MAGIC || header[4] !== 2 || header[5] !== 1) return true;
    const offset = header.readBigUInt64LE(0x20);
    const entrySize = header.readUInt16LE(0x36);
    const count = header.readUInt16LE(0x38);
    if (entrySize < 4) return true;
    const table = Buffer.alloc(entrySize * count);
    if (readSync(fd, table, 0, table.length, offset) < table.length) return true;
    for (let i = 0; i < count; i++) {
      if (table.readUInt32LE(i * entrySize) === PT_INTERP) return true;
    }
    return false;
  } catch {
    // A directory, a FIFO, or an offset past what a read takes: not an ELF64 file fx can read.
    return true;
  } finally {
    closeSync(fd);
  }
}
