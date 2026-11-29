// The pure-core-imports check of verify.ts: what the transcript window core's
// production code, everything above its `// Tests` line, may not hold.
// purity.test.ts tests it, and CI's Build & Test job runs that test.
import { readFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { REPO_ROOT } from "../lib/tlc.ts";

const IMPORTS_SCRIPT = join(REPO_ROOT, "scripts", "zig_imports.py");

/// Everything else the core may not do, by the text that would do it.
const IMPURE = [/std\.time/, /std\.Io/, /std\.fs/, /std\.process/, /std\.posix/, /std\.os/, /std\.Thread/, /@cImport/, /std\.crypto\.random/, /^var /m];

/// What the production code of the Zig file at `path` holds that the core may
/// not hold, one entry for each finding. Its imports are read the way
/// scripts/zig_imports.py reads them, so a call over several lines counts and
/// an `@import` in a comment or a string does not.
export function impurities(path: string): string[] {
  const source = readFileSync(path, "utf8");
  const testsAt = source.indexOf("// Tests");
  const code = testsAt < 0 ? source : source.slice(0, testsAt);
  // The line of `// Tests`, or the file's last line when it has none. An
  // import before `// Tests` on its line is production code, so it counts.
  const lastProductionLine = code.split("\n").length;
  const listed = Bun.spawnSync(["python3", IMPORTS_SCRIPT, basename(path)], { cwd: dirname(path), stdout: "pipe", stderr: "pipe" });
  if (listed.exitCode !== 0) throw new Error(`scripts/zig_imports.py exited ${listed.exitCode}: ${listed.stderr.toString().trim()}`);
  const imports = listed.stdout
    .toString()
    .split("\n")
    .flatMap((line) => {
      const call = /^.+?:(\d+):@import\("(.*)"\)$/.exec(line);
      return call && Number(call[1]) <= lastProductionLine && call[2] !== "std" ? [`@import("${call[2]}") at line ${call[1]}`] : [];
    });
  return [...imports, ...IMPURE.filter((pattern) => pattern.test(code)).map(String)];
}
