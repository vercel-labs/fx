// Checks that session_title/driver.ts refuses a bare, empty, or flag-like --only,
// the --only=<value> form, and a second --only, and writes no report when it
// does. The stub binary only has to exist: the driver refuses the value while
// it reads its options, before it creates its output folder.
//
//   bun test ./tests/tla/drivers/session_title/driver.test.ts

import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runRefusal } from "../acp/refusal";

const driver = join(import.meta.dir, "driver.ts");
const NEEDS = "--only needs a surface name";

const REFUSALS: ReadonlyArray<readonly [string, string[], string]> = [
  ["a bare --only", ["--only"], NEEDS],
  ["--only with an empty value", ["--only", ""], NEEDS],
  ["--only followed by a flag", ["--only", "--jobs", "4"], NEEDS],
  ["--only=<value>", ["--only=ask"], "--only=<value> is not supported"],
  ["a second --only", ["--only", "ask", "--only", "tui"], "--only may be given only once"],
  ["--only with a value that is a regular expression", ["--only", "("], "names no surface"],
  ["--only with a value that starts with a dash", ["--only", "-x"], "names no surface"],
  ["--only with a name that is no surface, in a list", ["--only", "ask,nope"], "names no surface"],
];

/// The report folders the driver wrote under `out`. context.ts makes an
/// fx-tla-driver-* folder on import, before the driver reads its arguments.
function reports(out: string): string[] {
  return existsSync(out) ? readdirSync(out).filter((name) => !name.startsWith("fx-tla-driver-")) : [];
}

for (const [name, args, message] of REFUSALS) {
  test(`driver.ts refuses ${name} before it writes a report`, async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-session-title-driver-"));
    try {
      const stub = join(root, "fx");
      writeFileSync(stub, "stub\n");
      const out = join(root, "out");
      const run = await runRefusal(driver, args, { FX_BIN: stub, FX_TLA_OUT: out }, join(root, "driver.log"));
      expect(run.exit).not.toBeNull();
      expect(run.exit).not.toBe(0);
      expect(run.output).toContain(message);
      expect(reports(out)).toEqual([]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 120_000);
}
