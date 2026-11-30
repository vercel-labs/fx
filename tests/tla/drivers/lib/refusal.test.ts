import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loggingStub } from "./refusal";

test("loggingStub logs one line per run from a path with shell characters", () => {
  const root = mkdtempSync(join(tmpdir(), "fx-logging-stub-"));
  const dir = join(root, "it's a $HOME `x` \"y\"");
  try {
    mkdirSync(dir);
    const { bin, started } = loggingStub(dir);
    expect(Bun.spawnSync([bin]).exitCode).toBe(0);
    expect(Bun.spawnSync([bin]).exitCode).toBe(0);
    expect(readFileSync(started, "utf8")).toBe("started\nstarted\n");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
