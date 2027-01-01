import { afterEach, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { measureOpen } from "./resume_key_latency";

const roots: string[] = [];
const startedPids: number[] = [];

function isRunning(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ESRCH") return false;
    throw error;
  }
}

afterEach(() => {
  for (const pid of startedPids.splice(0)) if (isRunning(pid)) process.kill(pid, "SIGKILL");
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

test("measuring an open stops fx when a key never shows", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-resume-key-test-"));
  roots.push(root);
  const home = join(root, "home");
  mkdirSync(home);
  const pidFile = join(root, "fx.pid");
  // Stands in for fx: shows the last question, then never echoes a key,
  // with the terminal's own echo off as fx turns it off.
  const fakeFx = join(root, "fake-fx");
  writeFileSync(fakeFx, `#!/bin/sh\nstty -echo\necho $$ > '${pidFile}'\necho 'Question 1.'\nexec sleep 600\n`);
  chmodSync(fakeFx, 0o755);
  await expect(measureOpen(home, root, "session-id", 1, { fxBin: fakeFx, keyCount: 1 })).rejects.toThrow("key q never showed");
  const pid = Number(readFileSync(pidFile, "utf8").trim());
  startedPids.push(pid);
  expect(isRunning(pid)).toBe(false);
}, 30_000);
