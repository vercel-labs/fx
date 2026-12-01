#!/usr/bin/env node
// Checks sdk/tests/test-left-out-symbols.mjs on small made-up files. A file
// must hold both the function names (.symtab) and the debug strings
// (.debug_str), since the name of a function LLVM inlined into a caller is
// only in .debug_str; a file without either is refused, never passed. The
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

function run(text, fileName) {
  const path = join(dir, fileName);
  writeFileSync(path, text);
  return spawnSync(process.execPath, [script, path], { encoding: "utf8", timeout: 30_000 });
}

function assertRefuses(result, message) {
  assert.equal(result.status, 1, `exit ${result.status}, stdout: ${result.stdout}`);
  assert.ok(!result.stdout.includes("PASS"), `a refused file passed: ${result.stdout}`);
  assert.ok(result.stderr.includes(message), `expected "${message}", got: ${result.stderr}`);
}

test("a file with .symtab and no .debug_str is refused", () => {
  assertRefuses(run(".symtab\0", "no-debug-str.node"), "has no .debug_str section");
});

test("a longer section name that starts with .debug_str is not .debug_str", () => {
  assertRefuses(run(".symtab\0.debug_str_offsets\0", "debug-str-offsets.node"), "has no .debug_str section");
});

test("a file with .debug_str and no .symtab is refused", () => {
  assertRefuses(run(".debug_str\0", "no-symtab.node"), "has no .symtab section");
});

test("a file with neither section names both", () => {
  const result = run("\0", "stripped.node");
  assertRefuses(result, "has no .symtab section");
  assert.ok(result.stderr.includes("has no .debug_str section"), result.stderr);
});

test("a file with both sections and no left-out name passes", () => {
  const result = run(".symtab\0.debug_str\0", "clean.node");
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.stdout.startsWith("PASS "), result.stdout);
});

test("a left-out name in a file with both sections fails and is named", () => {
  assertRefuses(run(".symtab\0.debug_str\0core.mcp_host.host.Host.destroy\0", "named.node"), "core.mcp_host.host.Host.destroy");
});

test("no file is a usage error", () => {
  const result = spawnSync(process.execPath, [script], { encoding: "utf8", timeout: 30_000 });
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
