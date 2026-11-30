// Checks that permission_modes/driver.ts refuses an --only that selects no plan,
// or that is not a valid pattern, and writes no report when it does. The stub
// binary logs its starts: the driver refuses the value before it starts fx.
//
//   bun test ./tests/tla/drivers/acp/permission_modes/driver.test.ts

import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loggingStub } from "../../lib/refusal";
import { ONLY_REFUSALS, acpReports, runRefusal } from "../refusal";

const driver = join(import.meta.dir, "driver.ts");

function scratch() {
  const root = mkdtempSync(join(tmpdir(), "fx-permission-modes-driver-"));
  const bin = join(root, "zig-out", "bin");
  mkdirSync(bin, { recursive: true });
  const { started } = loggingStub(root, bin);
  const out = join(root, "out");
  return { root, out, started, env: { FX_TLA_OUT: out }, worktree: ["--worktree", root], log: join(root, "driver.log") };
}

test("driver.ts --only with no plan that matches fails and writes no report", async () => {
  const s = scratch();
  try {
    const run = await runRefusal(driver, [...s.worktree, "--only", "no-such-plan"], s.env, s.log);
    expect(run.exit).not.toBeNull();
    expect(run.exit).not.toBe(0);
    expect(run.output).toContain("matches no plan");
    expect(acpReports(s.out)).toEqual([]);
    expect(existsSync(s.started)).toBe(false);
  } finally {
    rmSync(s.root, { recursive: true, force: true });
  }
}, 120_000);

for (const [name, args, message] of ONLY_REFUSALS) {
  test(`driver.ts refuses ${name} before it writes a report`, async () => {
    const s = scratch();
    try {
      const run = await runRefusal(driver, [...s.worktree, ...args], s.env, s.log);
      expect(run.exit).not.toBeNull();
      expect(run.exit).not.toBe(0);
      expect(run.output).toContain(message);
      expect(acpReports(s.out)).toEqual([]);
      expect(existsSync(s.started)).toBe(false);
    } finally {
      rmSync(s.root, { recursive: true, force: true });
    }
  }, 120_000);
}
