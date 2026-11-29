import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { impurities } from "./purity.ts";

const folders: string[] = [];

afterEach(() => {
  for (const folder of folders.splice(0)) rmSync(folder, { recursive: true, force: true });
});

/// A core file with `production` above its `// Tests` line and `tests` below it.
function core(production: string, tests = ""): string {
  const folder = mkdtempSync(join(tmpdir(), "fx-purity-"));
  folders.push(folder);
  const path = join(folder, "core.zig");
  writeFileSync(path, `${production}// Tests\n${tests}`);
  return path;
}

test("an import of std, also one with an escaped path, is pure", () => {
  expect(impurities(core('const std = @import("std");\nconst also = @import("\\x73td");\n'))).toEqual([]);
});

test("an import of another file over several lines is impure", () => {
  expect(impurities(core('const std = @import("std");\nconst other = @import(\n    "other.zig",\n);\n'))).toEqual([
    '@import("other.zig") at line 2',
  ]);
});

test("an import text in a comment or a string is not an import", () => {
  const production = [
    'const std = @import("std");',
    '// const other = @import("other.zig");',
    'const same = std.mem.eql(u8, "@import(", "other.zig");',
    "",
  ].join("\n");
  expect(impurities(core(production))).toEqual([]);
});

test("the tests may import other files", () => {
  expect(impurities(core('const std = @import("std");\n', 'const testing_helpers = @import("helpers.zig");\n'))).toEqual([]);
});

test("a reader failure stops the check with the reader's error", () => {
  expect(() => impurities(core('const std = @import("std");\nconst odd = @import("a\\"b.zig");\n'))).toThrow(
    /zig_imports\.py exited 2: .*core\.zig:2: an import path that a line cannot show/,
  );
});

test("other impure text in the production code is found", () => {
  expect(impurities(core('const std = @import("std");\nconst now = std.time.milliTimestamp;\n'))).toEqual(["/std\\.time/"]);
});
