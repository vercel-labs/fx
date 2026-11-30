// The folder `artifacts` (lib/context.ts) is made once, when the module loads, and every driver file of one `bun test`
// process shares it. A file that removes it takes it from the files that run after it (ENOENT at their `mkdtemp`), and
// which file runs first depends on how bun lists the folder, so only a check of the source is the same on every run:
// no driver file removes `artifacts`. A file removes its own `outDir(...)` folder instead.
import { expect, test } from "bun:test";
import { readFileSync, readdirSync } from "node:fs";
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

test("no driver file removes the folder that the files of one run share", () => {
  const files = testFiles(drivers);
  expect(files.length).toBeGreaterThan(10);
  const offenders = files.filter((file) => removes.test(readFileSync(file, "utf8")));
  expect(offenders).toEqual([]);
});
