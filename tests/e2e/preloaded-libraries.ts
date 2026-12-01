import { existsSync, readFileSync } from "node:fs";

// Whether `binary` loads the libraries in LD_PRELOAD, for tests that inject a
// fault that way. A static Linux binary has no ELF interpreter, so nothing acts
// on LD_PRELOAD: the release builds link fx statically with musl, and there an
// injected fault never happens. macOS binaries always load through dyld.
export function loadsPreloadedLibraries(binary: string): boolean {
  if (process.platform !== "linux" || !existsSync(binary)) return true;
  const elf = readFileSync(binary);
  const PT_INTERP = 3;
  if (elf.readUInt32BE(0) !== 0x7f454c46 || elf[4] !== 2 || elf[5] !== 1) return true;
  const offset = Number(elf.readBigUInt64LE(0x20));
  const size = elf.readUInt16LE(0x36);
  const count = elf.readUInt16LE(0x38);
  for (let i = 0; i < count; i++) {
    if (elf.readUInt32LE(offset + i * size) === PT_INTERP) return true;
  }
  return false;
}
