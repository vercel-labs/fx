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

test("loggingStub puts the stub in its second folder and the log in the first", () => {
  const root = mkdtempSync(join(tmpdir(), "fx-logging-stub-"));
  const bin = join(root, "zig-out", "bin");
  try {
    mkdirSync(bin, { recursive: true });
    const stub = loggingStub(root, bin);
    expect(stub.bin).toBe(join(bin, "fx"));
    expect(stub.started).toBe(join(root, "started.log"));
    expect(Bun.spawnSync([stub.bin]).exitCode).toBe(0);
    expect(readFileSync(stub.started, "utf8")).toBe("started\n");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
