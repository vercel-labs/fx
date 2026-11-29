// Checks that permission_modes/driver.ts refuses an --only pattern that matches
// no plan. The stub binary only has to exist: the driver refuses the pattern
// before it starts fx.
//
//   bun test ./tests/tla/drivers/acp/permission_modes/driver.test.ts

import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const driver = join(import.meta.dir, "driver.ts");

test("driver.ts --only with no plan that matches fails", async () => {
  const scratch = mkdtempSync(join(tmpdir(), "fx-permission-modes-driver-"));
  try {
    mkdirSync(join(scratch, "zig-out", "bin"), { recursive: true });
    writeFileSync(join(scratch, "zig-out", "bin", "fx"), "stub\n");
    const proc = Bun.spawn(["bun", driver, "--worktree", scratch, "--only", "no-such-plan"], {
      env: { ...process.env, FX_SOUND: "0", FX_TLA_OUT: join(scratch, "out") },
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
