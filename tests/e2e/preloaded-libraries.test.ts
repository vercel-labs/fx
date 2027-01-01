import { afterAll, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { elfHasInterpreter } from "./preloaded-libraries";

const PT_LOAD = 1;
const PT_INTERP = 3;
const PROGRAM_HEADER_BYTES = 56;
const dir = mkdtempSync(join(tmpdir(), "fx-preloaded-libraries-"));
afterAll(() => rmSync(dir, { recursive: true, force: true }));

// A little-endian ELF64 file whose program header table holds `types`, at `tableOffset`.
function elf64(types: number[], tableOffset = 64): Buffer {
  const file = Buffer.alloc(Math.max(64, tableOffset + types.length * PROGRAM_HEADER_BYTES));
  file.writeUInt32BE(0x7f454c46, 0);
  file[4] = 2;
  file[5] = 1;
  file.writeBigUInt64LE(BigInt(tableOffset), 0x20);
  file.writeUInt16LE(PROGRAM_HEADER_BYTES, 0x36);
  file.writeUInt16LE(types.length, 0x38);
  types.forEach((type, i) => file.writeUInt32LE(type, tableOffset + i * PROGRAM_HEADER_BYTES));
  return file;
}

function at(name: string, bytes: Buffer): string {
  const path = join(dir, name);
  writeFileSync(path, bytes);
  return path;
}

describe("elfHasInterpreter", () => {
  test("a dynamic ELF64 file has an interpreter", () => {
    expect(elfHasInterpreter(at("dynamic", elf64([PT_LOAD, PT_INTERP, PT_LOAD])))).toBe(true);
  });

  test("a static ELF64 file has none", () => {
    expect(elfHasInterpreter(at("static", elf64([PT_LOAD, PT_LOAD])))).toBe(false);
  });

  test("a table past the header's end is still read", () => {
    expect(elfHasInterpreter(at("far-static", elf64([PT_LOAD], 4096)))).toBe(false);
    expect(elfHasInterpreter(at("far-dynamic", elf64([PT_INTERP], 4096)))).toBe(true);
  });

  // fx can't tell these apart from a dynamic file, so the fault tests run and fail loudly.
  test.each([
    ["an empty file", Buffer.alloc(0)],
    ["a 16-byte ELF64 file", elf64([PT_LOAD]).subarray(0, 16)],
    ["a table offset past the end", (() => { const f = elf64([PT_LOAD]); f.writeBigUInt64LE(1_048_576n, 0x20); return f; })()],
    ["a table offset past what a read takes", (() => { const f = elf64([PT_LOAD]); f.writeBigUInt64LE(0xffff_ffff_ffff_ffffn, 0x20); return f; })()],
    ["a table cut short", elf64([PT_LOAD, PT_LOAD]).subarray(0, 64 + PROGRAM_HEADER_BYTES)],
    ["program headers too small to hold a type", (() => { const f = elf64([PT_LOAD]); f.writeUInt16LE(2, 0x36); return f; })()],
    ["a script", Buffer.from("#!/bin/sh\nexit 0\n")],
    ["a 32-bit ELF file", (() => { const f = elf64([PT_LOAD]); f[4] = 1; return f; })()],
  ])("%s counts as having one", (name, bytes) => {
    expect(elfHasInterpreter(at(name.replaceAll(" ", "-"), bytes))).toBe(true);
  });

  // A FIFO with no writer would block an ordinary open for good.
  test("a FIFO counts as having one, without waiting for a writer", () => {
    const fifo = join(dir, "fifo");
    expect(Bun.spawnSync(["mkfifo", fifo]).exitCode).toBe(0);
    expect(elfHasInterpreter(fifo)).toBe(true);
  }, 2_000);

  test("a missing file and a directory count as having one", () => {
    const folder = join(dir, "folder");
    mkdirSync(folder);
    expect(elfHasInterpreter(join(dir, "missing"))).toBe(true);
    expect(elfHasInterpreter(folder)).toBe(true);
  });
});
