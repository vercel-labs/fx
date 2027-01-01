// Checks Fixture.start, which spawns fx acp: when initialize fails, the child
// must not outlive dispose. The fake child answers initialize with an error,
// then reads stdin until stdin ends, so it stays alive unless someone closes it.
//
//   bun test ./tests/tla/drivers/acp/prompt_delivery/harness.test.ts

import { expect, test } from "bun:test";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Fixture } from "./harness";

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

test("Fixture.dispose closes the fx acp child whose initialize failed", async () => {
  const dir = mkdtempSync(join(tmpdir(), "fx-harness-init-error-"));
  const pidFile = join(dir, "fake.pid");
  const fake = join(dir, "fake-fx.sh");
  writeFileSync(
    fake,
    [
      "#!/bin/sh",
      `echo $$ > ${JSON.stringify(pidFile)}`,
      "while IFS= read -r line; do",
      `  printf '{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"boom"}}\\n'`,
      "done",
      "",
    ].join("\n"),
  );
  chmodSync(fake, 0o755);

  const fixture = new Fixture(fake);
  let pid = 0;
  try {
    await fixture.init();
    await expect(fixture.start()).rejects.toThrow("initialize failed");
    pid = Number(readFileSync(pidFile, "utf8").trim());
    await fixture.dispose();
    expect(alive(pid)).toBe(false);
  } finally {
    if (pid && alive(pid)) process.kill(pid, "SIGKILL");
    rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);
