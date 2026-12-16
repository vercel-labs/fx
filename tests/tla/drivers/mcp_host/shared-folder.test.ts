// The folder `artifacts` (lib/context.ts) is made once, when the module loads, and every driver file of one `bun test`
// process shares it. A file that removes it takes it from the files that run after it (ENOENT at their `mkdtemp`), and
// which file runs first depends on how bun lists the folder, so only a check of the source is the same on every run:
// no driver file removes `artifacts`. A file removes its own `outDir(...)` folder instead.
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const drivers = join(dirname(import.meta.path), "..");
const removes = /\b(?:rmSync|rmdirSync|unlinkSync|rm)\s*\(\s*artifacts\b/;

function testFiles(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return testFiles(path);
    return /\.test\.[cm]?[jt]s$/.test(entry.name) ? [path] : [];
  });
}

/// The files that remove `artifacts`. A removal names the folder, so a search of each file's raw bytes for the name
/// skips the rest before any decoding; `prefilter: false` decodes every file, for the parity check.
function removers(files: string[], prefilter = true): string[] {
  return files.filter((file) => {
    const bytes = readFileSync(file);
    if (prefilter && bytes.indexOf("artifacts") < 0) return false;
    return removes.test(bytes.toString("utf8"));
  });
}

test("no driver file removes the folder that the files of one run share", () => {
  const files = testFiles(drivers);
  expect(files.length).toBeGreaterThan(10);
  expect(removers(files)).toEqual([]);
  // It reads every driver file, which on a loaded runner can pass Bun's 5 s default.
}, 30_000);

test("the shared-folder check finds the same removers with its raw-byte search as without it", () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-shared-folder-check-"));
  try {
    mkdirSync(join(dir, "nested"));
    // The folder's name comes from a constant, so this file's own text, which
    // the first test reads, removes nothing.
    const folder = "artifacts";
    const sources: Record<string, string> = {
      "removes.test.ts": `rmSync(${folder}, { recursive: true, force: true });\n`,
      "nested/unlinks.test.ts": `unlinkSync( ${folder} );\n`,
      // Names the folder but removes its own one.
      "names.test.ts": `const dir = join(${folder}, "mine");\nrmSync(dir, { recursive: true });\n`,
      // Names neither.
      "plain.test.ts": "export {};\n",
      // Not a test file.
      "helper.ts": `rmSync(${folder});\n`,
    };
    for (const [name, source] of Object.entries(sources)) writeFileSync(join(dir, name), source);
    const files = testFiles(dir).sort();
    expect(files.map((file) => file.slice(dir.length + 1))).toEqual(["names.test.ts", "nested/unlinks.test.ts", "plain.test.ts", "removes.test.ts"]);
    const found = removers(files).map((file) => file.slice(dir.length + 1));
    expect(found).toEqual(["nested/unlinks.test.ts", "removes.test.ts"]);
    expect(removers(files, false).map((file) => file.slice(dir.length + 1))).toEqual(found);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
