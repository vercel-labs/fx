// Checks that runner/driver.ts refuses a bare, empty, or flag-like --only, the
// --only=<value> form, and a second --only, and writes no report when it does.
// The stub binary only has to exist: the driver refuses the value before it
// runs a fixture.
//
//   bun test ./tests/tla/drivers/runner/driver.test.ts

import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runRefusal } from "../lib/refusal";

const driver = join(import.meta.dir, "driver.ts");
const NEEDS = "--only needs a fixture name";

const REFUSALS: ReadonlyArray<readonly [string, string[], string]> = [
  ["a bare --only", ["--self-check", "--only"], NEEDS],
  ["--only with an empty value", ["--self-check", "--only", ""], NEEDS],
  ["--only followed by a flag", ["--self-check", "--only", "--jobs", "4"], NEEDS],
  ["--only=<value>", ["--self-check", "--only=ac-05"], "--only=<value> is not supported"],
  ["a second --only", ["--self-check", "--only", "ac-05", "--only", "ac-05"], "--only may be given only once"],
];

/// The report folders the driver wrote under `out`. context.ts makes an
/// fx-tla-driver-* folder on import, before the driver reads its arguments.
function reports(out: string): string[] {
  return existsSync(out) ? readdirSync(out).filter((name) => !name.startsWith("fx-tla-driver-")) : [];
}

for (const [name, args, message] of REFUSALS) {
  test(`driver.ts refuses ${name} before it writes a report`, async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-runner-driver-"));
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

const NEXT_REFUSALS: ReadonlyArray<readonly [string, string]> = [
  ["an --only that matches no fixture", "nope"],
  ["an --only that is a regular expression", "("],
  ["an --only that starts with a dash", "-x"],
];

for (const [name, only] of NEXT_REFUSALS) {
  test(`driver.ts --next refuses ${name} before it writes a report or starts fx`, async () => {
    const root = mkdtempSync(join(tmpdir(), "fx-runner-driver-"));
    try {
      const started = join(root, "started.log");
      const stub = join(root, "fx");
      writeFileSync(stub, `#!/bin/sh\necho started >> '${started}'\n`, { mode: 0o755 });
      const out = join(root, "out");
      const run = await runRefusal(driver, ["--next", "--only", only], { FX_BIN: stub, FX_TLA_OUT: out }, join(root, "driver.log"));
      expect(run.exit).toBe(2);
      expect(run.output).toContain(`no fixtures match ${only}`);
      expect(reports(out)).toEqual([]);
      expect(existsSync(started)).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 120_000);
}
