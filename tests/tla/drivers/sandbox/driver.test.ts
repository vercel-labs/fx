// Checks that sandbox/driver.ts refuses a bare, empty, or flag-like --only, the
// --only=<value> form, and a second --only, and writes no report when it does.
// The stub binary logs its starts: the driver refuses the value before it
// starts fx or runs a scenario.
//
//   bun test ./tests/tla/drivers/sandbox/driver.test.ts

import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loggingStub, runRefusal } from "../lib/refusal";

const driver = join(import.meta.dir, "driver.ts");
const NEEDS = "--only needs a scenario name";

const REFUSALS: ReadonlyArray<readonly [string, string[], string]> = [
  ["a bare --only", ["--only"], NEEDS],
  ["--only with an empty value", ["--only", ""], NEEDS],
  ["--only followed by a flag", ["--only", "--jobs", "4"], NEEDS],
  ["--only=<value>", ["--only=workspace-stop"], "--only=<value> is not supported"],
  ["a second --only", ["--only", "workspace-stop", "--only", "workspace-stop"], "--only may be given only once"],
];

/// The report folders the driver wrote under `out`. context.ts makes an
/// fx-tla-driver-* folder on import, before the driver reads its arguments.
function reports(out: string): string[] {
  return existsSync(out) ? readdirSync(out).filter((name) => !name.startsWith("fx-tla-driver-")) : [];
}

for (const [name, args, message] of REFUSALS) {
  test(`driver.ts refuses ${name} before it writes a report`, async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-sandbox-driver-"));
    try {
      const { bin, started } = loggingStub(root);
      const out = join(root, "out");
      const run = await runRefusal(driver, args, { FX_BIN: bin, FX_TLA_OUT: out }, join(root, "driver.log"));
      expect(run.exit).not.toBeNull();
      expect(run.exit).not.toBe(0);
      expect(run.output).toContain(message);
      expect(reports(out)).toEqual([]);
      expect(existsSync(started)).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 120_000);
}
