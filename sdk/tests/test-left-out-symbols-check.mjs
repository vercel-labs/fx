#!/usr/bin/env node
// Checks sdk/tests/test-left-out-symbols.mjs on small ELF64 files made here. A
// file must have sections named exactly .symtab and .debug_str in its section
// headers, since the name of a function LLVM inlined into a caller is only in
// .debug_str; a file without either is refused, never passed. A left-out name
// counts only as a whole function name or the end of a debug string. The
// fixtures go to a temporary directory and the check runs as a child process,
// as CI runs it. Each case prints PASS or FAIL, and the process exits 1 when
// any case fails.
//
//   node sdk/tests/test-left-out-symbols-check.mjs
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("./test-left-out-symbols.mjs", import.meta.url));
const dir = mkdtempSync(join(tmpdir(), "left-out-symbols-"));
const cases = [];

function test(name, body) {
  cases.push({ name, body });
}

function check(...paths) {
  return spawnSync(process.execPath, [script, ...paths], { encoding: "utf8", timeout: 30_000 });
}

function write(bytes, fileName) {
  const path = join(dir, fileName);
  writeFileSync(path, bytes);
  return path;
}

function run(bytes, fileName) {
  return check(write(bytes, fileName));
}

function assertNoStack(result) {
  assert.ok(!/\n\s+at /.test(result.stderr), `a raw Node.js stack: ${result.stderr}`);
}

function assertRefuses(result, message) {
  assert.equal(result.status, 1, `exit ${result.status}, stdout: ${result.stdout}`);
  assert.ok(!result.stdout.includes("PASS"), `a refused file passed: ${result.stdout}`);
  assert.ok(result.stderr.includes(message), `expected "${message}", got: ${result.stderr}`);
  assertNoStack(result);
}

function assertPasses(result) {
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.stdout.startsWith("PASS "), result.stdout);
}

// ELF64, little-endian: a 64-byte header, each section's bytes, then the
// section header table, whose entry 0 is the null section and whose last
// entry is .shstrtab.
const ELF_HEADER_BYTES = 64;
const SECTION_HEADER_BYTES = 64;
const SYMBOL_BYTES = 24;
const SHT_PROGBITS = 1;
const SHT_SYMTAB = 2;
const SHT_STRTAB = 3;
const SHT_RELA = 4;
const STT_OBJECT = 1;
const STT_FUNC = 2;

// A string table of `list`, and the offset of each string in it.
function strings(list) {
  const offsets = new Map();
  let text = "\0";
  for (const item of list) {
    offsets.set(item, text.length);
    text += `${item}\0`;
  }
  return { data: Buffer.from(text), offsets };
}

function elfHeader(tableOffset, count, namesIndex) {
  const header = Buffer.alloc(ELF_HEADER_BYTES);
  header.set([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1], 0);
  header.writeBigUInt64LE(BigInt(tableOffset), 0x28);
  header.writeUInt16LE(SECTION_HEADER_BYTES, 0x3a);
  header.writeUInt16LE(count, 0x3c);
  header.writeUInt16LE(namesIndex, 0x3e);
  return header;
}

// Each section is { name, data, type, link }, `link` naming another section.
// `names` replaces the section name table, for names a linker merged.
function elf64(sections, { names } = {}) {
  const table = names ?? strings([...sections.map((section) => section.name), ".shstrtab"]);
  const all = [...sections, { name: ".shstrtab", type: SHT_STRTAB, data: table.data }];
  const indexOf = (name) => all.findIndex((section) => section.name === name) + 1;
  const headers = Buffer.alloc((all.length + 1) * SECTION_HEADER_BYTES);
  let offset = ELF_HEADER_BYTES;
  all.forEach((section, index) => {
    const at = (index + 1) * SECTION_HEADER_BYTES;
    headers.writeUInt32LE(table.offsets.get(section.name), at);
    headers.writeUInt32LE(section.type ?? SHT_PROGBITS, at + 4);
    headers.writeBigUInt64LE(BigInt(offset), at + 24);
    headers.writeBigUInt64LE(BigInt(section.data.length), at + 32);
    headers.writeUInt32LE(section.link ? indexOf(section.link) : 0, at + 40);
    offset += section.data.length;
  });
  return Buffer.concat([elfHeader(offset, all.length + 1, all.length), ...all.map((section) => section.data), headers]);
}

// .symtab and its .strtab, holding `symbols` ({ name, type }).
function symbolSections(symbols, symtabName = ".symtab") {
  const names = strings(symbols.map((symbol) => symbol.name));
  const symtab = Buffer.alloc((symbols.length + 1) * SYMBOL_BYTES);
  symbols.forEach((symbol, index) => {
    const at = (index + 1) * SYMBOL_BYTES;
    symtab.writeUInt32LE(names.offsets.get(symbol.name), at);
    symtab[at + 4] = symbol.type ?? STT_FUNC;
    symtab.writeBigUInt64LE(BigInt(0x1000 + index * 16), at + 8);
    symtab.writeBigUInt64LE(16n, at + 16);
  });
  return [
    { name: symtabName, type: SHT_SYMTAB, data: symtab, link: ".strtab" },
    { name: ".strtab", type: SHT_STRTAB, data: names.data },
  ];
}

function debugStr(list, name = ".debug_str") {
  return { name, data: strings(list).data };
}

// A function and a debug string that every real addon has some of, since a
// file whose sections hold no name at all is refused.
const keptFunction = { name: "core.agent.runtime.agent.Agent.init" };
const keptString = "init";

// An addon with both sections: `functions` in .symtab, `debugStrings` in
// .debug_str, each after the kept one, and any `extra` sections.
function addon({ functions = [], debugStrings = [], extra = [] } = {}) {
  return elf64([
    ...symbolSections([keptFunction, ...functions.map((name) => ({ name }))]),
    debugStr([keptString, ...debugStrings]),
    ...extra,
  ]);
}

const leftOutName = "core.mcp_host.host.Host.destroy";

test("a file with .symtab and no .debug_str is refused", () => {
  assertRefuses(run(elf64(symbolSections([])), "no-debug-str.node"), "has no .debug_str section");
});

test("a .debug_str_offsets section is not .debug_str", () => {
  const file = elf64([...symbolSections([]), debugStr([], ".debug_str_offsets")]);
  assertRefuses(run(file, "debug-str-offsets.node"), "has no .debug_str section");
});

test("a .rela.debug_str section is not .debug_str, though its name ends with it", () => {
  const file = elf64([...symbolSections([]), { name: ".rela.debug_str", type: SHT_RELA, data: Buffer.alloc(0) }]);
  assertRefuses(run(file, "rela-debug-str.node"), "has no .debug_str section");
});

test("a section whose header names the tail of .rela.debug_str is .debug_str", () => {
  const names = strings([".symtab", ".strtab", ".rela.debug_str", ".shstrtab"]);
  names.offsets.set(".debug_str", names.offsets.get(".rela.debug_str") + ".rela".length);
  const file = elf64([
    ...symbolSections([keptFunction]),
    { name: ".rela.debug_str", type: SHT_RELA, data: Buffer.alloc(0) },
    debugStr([keptString]),
  ], { names });
  assertPasses(run(file, "merged-names.node"));
});

test("sections named x.symtab and x.debug_str are neither section", () => {
  const file = elf64([...symbolSections([], "x.symtab"), debugStr([], "x.debug_str")]);
  const result = run(file, "suffix.node");
  assertRefuses(result, "has no .symtab section");
  assert.ok(result.stderr.includes("has no .debug_str section"), result.stderr);
});

test("a file with .debug_str and no .symtab is refused", () => {
  assertRefuses(run(elf64([debugStr([])]), "no-symtab.node"), "has no .symtab section");
});

test("an ELF64 file with no section table names both sections", () => {
  const result = run(elfHeader(0, 0, 0), "stripped.node");
  assertRefuses(result, "has no .symtab section");
  assert.ok(result.stderr.includes("has no .debug_str section"), result.stderr);
});

test("a file that is not ELF is refused, whatever bytes it holds", () => {
  assertRefuses(run(".symtab\0.debug_str\0", "not-elf.node"), "is not an ELF file");
});

test("a section table that runs past the end of the file is refused", () => {
  const file = addon();
  assertRefuses(run(file.subarray(0, file.length - 8), "cut.node"), "the section header table runs past the end of the file");
});

test("a file with both sections and no left-out name passes", () => {
  assertPasses(run(addon(), "clean.node"));
});

test("a .symtab that names no function is refused, since it could hide every name", () => {
  const file = elf64([...symbolSections([{ name: leftOutName, type: STT_OBJECT }]), debugStr([keptString])]);
  assertRefuses(run(file, "no-functions.node"), "has no function names in its .symtab section");
});

test("an empty .debug_str is refused, since it could hide every name", () => {
  const file = elf64([...symbolSections([keptFunction]), { name: ".debug_str", data: Buffer.alloc(0) }]);
  assertRefuses(run(file, "empty-debug-str.node"), "has no strings in its .debug_str section");
});

test("a left-out function symbol fails and is named", () => {
  assertRefuses(run(addon({ functions: [leftOutName] }), "symbol.node"), leftOutName);
});

test("a left-out name that is a whole debug string fails and is named", () => {
  assertRefuses(run(addon({ debugStrings: [leftOutName] }), "debug-string.node"), leftOutName);
});

test("a left-out name that ends a longer debug string fails, since a merged string may point there", () => {
  assertRefuses(run(addon({ debugStrings: [`x.${leftOutName}`] }), "debug-tail.node"), leftOutName);
});

test("a longer name that starts with a left-out name passes", () => {
  const longer = "core.subagent.tool_host.Runtime.quietly";
  assertPasses(run(addon({ functions: [longer], debugStrings: [longer] }), "prefix.node"));
});

test("a left-out name as a data symbol or as text in another section passes", () => {
  const file = elf64([
    ...symbolSections([keptFunction, { name: leftOutName, type: STT_OBJECT }]),
    debugStr([keptString]),
    { name: ".rodata", data: Buffer.from(`${leftOutName}\0`) },
  ]);
  assertPasses(run(file, "elsewhere.node"));
});

test("each file is checked, and one that fails fails the run", () => {
  const result = check(write(addon(), "first.node"), write(addon({ functions: [leftOutName] }), "second.node"));
  assert.equal(result.status, 1, result.stdout);
  assert.ok(result.stdout.includes("PASS ") && result.stdout.includes("first.node"), result.stdout);
  assert.ok(result.stderr.includes("second.node") && result.stderr.includes(leftOutName), result.stderr);
});

test("a missing file is refused with the reason", () => {
  assertRefuses(check(join(dir, "missing.node")), "cannot be read: ENOENT");
});

test("a directory is refused with the reason", () => {
  assertRefuses(check(dir), "cannot be read: EISDIR");
});

test("no file is a usage error", () => {
  const result = check();
  assert.equal(result.status, 2, result.stderr);
  assert.ok(result.stderr.includes("usage:"), result.stderr);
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
