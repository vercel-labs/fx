// Checks that prompt_delivery/driver.ts refuses an --only that selects no plan,
// or that is not a valid pattern, and writes no report when it does. The stub
// binary logs its starts: the driver refuses the value before it starts fx.
//
//   bun test ./tests/tla/drivers/acp/prompt_delivery/driver.test.ts

import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loggingStub } from "../../lib/refusal";
import { ONLY_REFUSALS, acpReports, runRefusal } from "../refusal";

const driver = join(import.meta.dir, "driver.ts");

function scratch() {
  const root = mkdtempSync(join(tmpdir(), "fx-prompt-delivery-driver-"));
  const { bin, started } = loggingStub(root);
  const out = join(root, "out");
  return { root, out, started, env: { FX_BIN: bin, FX_TLA_OUT: out }, log: join(root, "driver.log") };
}

test("driver.ts --only with no plan that matches fails and writes no report", async () => {
  const s = scratch();
  try {
    const run = await runRefusal(driver, ["--only", "no-such-plan"], s.env, s.log);
    expect(run.exit).not.toBeNull();
    expect(run.exit).not.toBe(0);
    expect(run.output).toContain("matches no plan");
    expect(acpReports(s.out)).toEqual([]);
    expect(existsSync(s.started)).toBe(false);
  } finally {
    rmSync(s.root, { recursive: true, force: true });
  }
}, 120_000);

test("driver.ts with a valid --only writes exactly one report folder under FX_TLA_OUT", async () => {
  const s = scratch();
  try {
    const run = await runRefusal(driver, ["--only", "^t2-steer-continues-at-reply-end$"], s.env, s.log);
    expect(run.exit).not.toBeNull();
    expect(acpReports(s.out)).toHaveLength(1);
  } finally {
    rmSync(s.root, { recursive: true, force: true });
  }
}, 120_000);

for (const [name, args, message] of ONLY_REFUSALS) {
  test(`driver.ts refuses ${name} before it writes a report`, async () => {
    const s = scratch();
    try {
      const run = await runRefusal(driver, args, s.env, s.log);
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
