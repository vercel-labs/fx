#!/usr/bin/env node
// Checks sdk/scripts/report-namespace-sizes.mjs on small WASM and ELF64 files.
// The valid ones must be reported by namespace, and the malformed ones must be
// refused with the script's own message, never a raw Node.js error or an
// <unnamed> row. The fixtures go to a temporary directory and the script runs
// as a child process, as CI runs it. Each case prints PASS or FAIL, and the
// process exits 1 when any case fails.
//
//   node sdk/tests/test-report-namespace-sizes.mjs
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("../scripts/report-namespace-sizes.mjs", import.meta.url));
const dir = mkdtempSync(join(tmpdir(), "report-namespace-sizes-"));
const cases = [];

function test(name, body) {
  cases.push({ name, body });
}

function run(bytes, fileName, { timeoutMs = 30_000 } = {}) {
  const path = join(dir, fileName);
  writeFileSync(path, bytes);
  return spawnSync(process.execPath, [script, path], {
    encoding: "utf8",
    timeout: timeoutMs,
    // An empty value keeps the script from appending to a CI job summary.
    env: { ...process.env, GITHUB_STEP_SUMMARY: "" },
  });
}

function assertReports(result, lines) {
  assert.equal(result.status, 0, result.stderr);
  for (const line of lines) assert.ok(result.stdout.includes(line), `missing "${line}" in:\n${result.stdout}`);
}

function assertRefuses(result, message) {
  assert.equal(result.status, 1, `exit ${result.status}, stdout: ${result.stdout}`);
  assert.equal(result.stdout, "", "a refused file prints no report");
  assert.ok(result.stderr.includes(message), `expected "${message}", got: ${result.stderr}`);
  assert.ok(!result.stderr.includes("RangeError"), `a raw RangeError: ${result.stderr}`);
}

// WASM. Each function body is 2 bytes (no locals, end), so each function takes
// 3 code bytes with its size prefix. Without the name section, the module is
// stripped.
const WASM_HEADER = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];

function uleb(value) {
  const out = [];
  let rest = value;
  do {
    let byte = rest & 0x7f;
    rest >>>= 7;
    if (rest !== 0) byte |= 0x80;
    out.push(byte);
  } while (rest !== 0);
  return out;
}

function wasmName(text) {
  const bytes = [...Buffer.from(text, "utf8")];
  return [...uleb(bytes.length), ...bytes];
}

function wasmSection(id, payload) {
  return [id, ...uleb(payload.length), ...payload];
}

function wasm(names, { nameSection = true } = {}) {
  const code = [...uleb(names.length), ...names.flatMap(() => [2, 0x00, 0x0b])];
  const functionNames = [...uleb(names.length), ...names.flatMap((text, index) => [...uleb(index), ...wasmName(text)])];
  const nameCustom = [...wasmName("name"), 1, ...uleb(functionNames.length), ...functionNames];
  const sections = [wasmSection(10, code), ...(nameSection ? [wasmSection(0, nameCustom)] : [])];
  return Buffer.from([...WASM_HEADER, ...sections.flat()]);
}

// ELF64, little-endian. The section table holds a null entry, an optional
// .symtab, and a .strtab. `after` bytes follow the string table in the file.
const ELF_HEADER_BYTES = 64;
const ELF_SECTION_HEADER_BYTES = 64;
const ELF_SYMBOL_BYTES = 24;
const ELF_TYPE_SYMTAB = 2;
const ELF_TYPE_STRTAB = 3;
const ELF_TYPE_FUNC = 2;

function elfFunction(nameOffset, address, size) {
  return { nameOffset, type: ELF_TYPE_FUNC, address, size };
}

function elf64({ strtab, symbols = null, after = Buffer.alloc(0) }) {
  const sectionCount = symbols ? 3 : 2;
  const symbolOffset = ELF_HEADER_BYTES + sectionCount * ELF_SECTION_HEADER_BYTES;
  const symbolTableBytes = symbols ? symbols.length * ELF_SYMBOL_BYTES : 0;
  const strtabOffset = symbolOffset + symbolTableBytes;
  const bytes = Buffer.alloc(strtabOffset + strtab.length);
  bytes.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1], 0);
  bytes.writeBigUInt64LE(BigInt(ELF_HEADER_BYTES), 0x28);
  bytes.writeUInt16LE(ELF_SECTION_HEADER_BYTES, 0x3a);
  bytes.writeUInt16LE(sectionCount, 0x3c);
  const strtabIndex = symbols ? 2 : 1;
  const writeSection = (index, type, offset, size, link) => {
    const at = ELF_HEADER_BYTES + index * ELF_SECTION_HEADER_BYTES;
    bytes.writeUInt32LE(type, at + 4);
    bytes.writeBigUInt64LE(BigInt(offset), at + 24);
    bytes.writeBigUInt64LE(BigInt(size), at + 32);
    bytes.writeUInt32LE(link, at + 40);
  };
  if (symbols) writeSection(1, ELF_TYPE_SYMTAB, symbolOffset, symbolTableBytes, strtabIndex);
  writeSection(strtabIndex, ELF_TYPE_STRTAB, strtabOffset, strtab.length, 0);
  (symbols ?? []).forEach((symbol, index) => {
    const at = symbolOffset + index * ELF_SYMBOL_BYTES;
    bytes.writeUInt32LE(symbol.nameOffset, at);
    bytes[at + 4] = symbol.type;
    bytes.writeBigUInt64LE(BigInt(symbol.address), at + 8);
    bytes.writeBigUInt64LE(BigInt(symbol.size), at + 16);
  });
  bytes.set(strtab, strtabOffset);
  return Buffer.concat([bytes, after]);
}

const STRTAB = Buffer.from("\0core.agent.run\0", "ascii");

test("a valid WASM with a name section reports its namespace", () => {
  assertReports(run(wasm(["core.agent.run"]), "valid.wasm"), [
    "Total code: 3 bytes in 1 functions.",
    "| `core.agent` | 3 | 100.0% | 1 |",
  ]);
});

test("a valid ELF64 with .symtab and .strtab reports its namespace", () => {
  const file = elf64({ strtab: STRTAB, symbols: [elfFunction(1, 0x1000, 16)] });
  assertReports(run(file, "valid.elf"), [
    "Total code: 16 bytes in 1 functions.",
    "| `core.agent` | 16 | 100.0% | 1 |",
  ]);
});

test("Zig names with nested generic parentheses group under their namespace", () => {
  const result = run(wasm(["core.agent.List(foo.bar(baz.qux)).push", "core.agent.Map(a.(b.c)).get"]), "nested.wasm");
  assertReports(result, ["Total code: 6 bytes in 2 functions.", "| `core.agent` | 6 | 100.0% | 2 |"]);
  assert.ok(!result.stdout.includes("`core.agent.List"), "a generic argument became a namespace");
});

test("a stripped WASM is refused with the no-function-names message", () => {
  assertRefuses(run(wasm(["core.agent.run"], { nameSection: false }), "stripped.wasm"), "has no function names");
});

test("a stripped ELF64 without .symtab is refused with the no-.symtab message", () => {
  assertRefuses(run(elf64({ strtab: STRTAB }), "stripped.elf"), "has no .symtab section");
});

test("an ELF64 .symtab with no named functions is refused with the no-function-names message", () => {
  const file = elf64({ strtab: STRTAB, symbols: [elfFunction(0, 0x1000, 16)] });
  assertRefuses(run(file, "unnamed.elf"), "has no function names");
});

// Two symbols: the first is valid, so an <unnamed> row would show up as a
// successful report rather than an error.
test("a symbol name that starts at the end of .strtab is refused, not read as <unnamed>", () => {
  const file = elf64({
    strtab: STRTAB,
    symbols: [elfFunction(1, 0x1000, 16), elfFunction(STRTAB.length, 0x2000, 16)],
    after: Buffer.from([0]),
  });
  assertRefuses(run(file, "boundary.elf"), "a symbol name runs past its string table");
});

test("a symbol name with no NUL inside .strtab is refused", () => {
  const strtab = Buffer.from("\0core.agent.run\0abc", "ascii");
  const file = elf64({
    strtab,
    symbols: [elfFunction(1, 0x1000, 16), elfFunction(STRTAB.length, 0x2000, 16)],
    after: Buffer.from([0]),
  });
  assertRefuses(run(file, "unterminated.elf"), "a symbol name runs past its string table");
});

test("a symbol name at the end of the file with no NUL is refused", () => {
  const strtab = Buffer.from("\0core.agent.run\0abc", "ascii");
  const file = elf64({
    strtab,
    symbols: [elfFunction(1, 0x1000, 16), elfFunction(STRTAB.length, 0x2000, 16)],
  });
  assertRefuses(run(file, "eof.elf"), "a symbol name runs past its string table");
});

test("an ELF64 section header entry smaller than 64 bytes is refused", () => {
  const file = Buffer.alloc(72);
  file.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1], 0);
  file.writeBigUInt64LE(BigInt(ELF_HEADER_BYTES), 0x28);
  file.writeUInt16LE(8, 0x3a);
  file.writeUInt16LE(1, 0x3c);
  assertRefuses(run(file, "short-entry.elf"), "an ELF section header is smaller than 64 bytes");
});

test("a WASM whose code section is cut short is refused with the unexpected-end message", () => {
  // The section declares 10 payload bytes, and the file holds 4.
  const file = Buffer.from([...WASM_HEADER, 10, 10, 1, 2, 0x00, 0x0b]);
  assertRefuses(run(file, "cut-short.wasm"), "unexpected end of data");
});

// A script that loops on a file never exits, so these cases stop it well
// before the 30-second default: a timed-out run has no exit status.
const LOOP_TIMEOUT_MS = 5_000;

test("a WASM section size of 148 continuation bytes is refused, not read forever", () => {
  // 148 bytes of 0x80 overflow the decoder's scale to Infinity, and the value
  // to NaN, which no length check refuses.
  const file = Buffer.from([...WASM_HEADER, 10, ...new Array(148).fill(0x80), 0x00]);
  assertRefuses(run(file, "overlong-uleb.wasm", { timeoutMs: LOOP_TIMEOUT_MS }), "a LEB128 number at byte 9 runs past 10 bytes");
});

test("a WASM LEB128 number longer than 10 bytes is refused", () => {
  const file = Buffer.from([...WASM_HEADER, 10, ...new Array(10).fill(0x80), 0x01]);
  assertRefuses(run(file, "eleven-byte-uleb.wasm", { timeoutMs: LOOP_TIMEOUT_MS }), "a LEB128 number at byte 9 runs past 10 bytes");
});

test("a WASM LEB128 number of 2^53 in 8 bytes is refused as larger than a safe integer", () => {
  const file = Buffer.from([...WASM_HEADER, 10, ...new Array(7).fill(0x80), 0x10]);
  assertRefuses(run(file, "unsafe-uleb.wasm", { timeoutMs: LOOP_TIMEOUT_MS }), "a LEB128 number at byte 9 is larger than 9007199254740991");
});

test("a table64 import maximum longer than 10 bytes is refused, though the report skips limits", () => {
  // The same table import as below, with an 11-byte maximum from byte 19.
  const overlongMax = [...new Array(10).fill(0xff), 0x01];
  const tableImport = [1, ...wasmName("m"), ...wasmName("t"), 1, 0x70, 0x05, 0x00, ...overlongMax];
  const module = wasm(["core.agent.run"]);
  const file = Buffer.concat([module.subarray(0, WASM_HEADER.length), Buffer.from(wasmSection(2, tableImport)), module.subarray(WASM_HEADER.length)]);
  assertRefuses(run(file, "table64-overlong-max.wasm", { timeoutMs: LOOP_TIMEOUT_MS }), "a LEB128 number at byte 19 runs past 10 bytes");
});

test("a table64 import whose maximum is larger than a safe integer is skipped, and the module is reported", () => {
  // One table import: module "m", field "t", funcref, table64 limits with a
  // maximum of 2^64 - 1 in 10 bytes. The report skips limits without using them.
  const maxU64 = [...new Array(9).fill(0xff), 0x01];
  const tableImport = [1, ...wasmName("m"), ...wasmName("t"), 1, 0x70, 0x05, 0x00, ...maxU64];
  const module = wasm(["core.agent.run"]);
  const file = Buffer.concat([module.subarray(0, WASM_HEADER.length), Buffer.from(wasmSection(2, tableImport)), module.subarray(WASM_HEADER.length)]);
  assertReports(run(file, "table64-import.wasm", { timeoutMs: LOOP_TIMEOUT_MS }), [
    "Total code: 3 bytes in 1 functions.",
    "| `core.agent` | 3 | 100.0% | 1 |",
  ]);
});

test("a sectionless ELF64 is refused with the no-.symtab message", () => {
  // No section header table: e_shoff, e_shentsize, and e_shnum are all 0.
  const file = Buffer.alloc(ELF_HEADER_BYTES);
  file.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1], 0);
  assertRefuses(run(file, "sectionless.elf"), "has no .symtab section (build with -Dlibfx-symbols=true)");
});

test("a WASM with a bad version is refused with the unsupported-version message", () => {
  const file = wasm(["core.agent.run"]);
  file[4] = 2;
  assertRefuses(run(file, "bad-version.wasm"), "is a wasm file of an unsupported version");
});

let failed = 0;
for (const { name, body } of cases) {
  try {
    body();
    console.log(`PASS ${name}`);
  } catch (error) {
    failed += 1;
    console.log(`FAIL ${name}: ${error.message.split("\n")[0]}`);
  }
}
rmSync(dir, { recursive: true, force: true });
console.log(failed === 0 ? `all ${cases.length} cases passed` : `${failed} of ${cases.length} cases failed`);
process.exitCode = failed === 0 ? 0 : 1;
