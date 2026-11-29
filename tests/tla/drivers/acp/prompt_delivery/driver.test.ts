// Checks that prompt_delivery/driver.ts refuses an --only pattern that matches
// no plan. The stub binary only has to exist: the driver refuses the pattern
// before it starts fx.
//
//   bun test ./tests/tla/drivers/acp/prompt_delivery/driver.test.ts

import { expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const driver = join(import.meta.dir, "driver.ts");

test("driver.ts --only with no plan that matches fails", async () => {
  const scratch = mkdtempSync(join(tmpdir(), "fx-prompt-delivery-driver-"));
  try {
    const stub = join(scratch, "fx");
    writeFileSync(stub, "stub\n");
    const proc = Bun.spawn(["bun", driver, "--only", "no-such-plan"], {
      env: { ...process.env, FX_BIN: stub, FX_SOUND: "0", FX_TLA_OUT: join(scratch, "out") },
      stdout: "pipe",
      stderr: "pipe",
    });
    const [stdout, stderr, exit] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
      proc.exited,
    ]);
    expect(exit).not.toBe(0);
    expect(stdout + stderr).toContain("matches no plan");
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}, 600_000);
