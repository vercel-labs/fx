import { afterEach, expect, mock, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Stand-ins for the fx ask runner and the fake gateway that the benchmark
// imports, so a test can make fx ask fail and see whether the gateway stopped.
let gatewayStops = 0;
mock.module("../tests/evals/eval-helpers", () => ({
  FX_BIN: "/nonexistent/fx",
  runFx: async () => ({ code: 1, stdout: "", stderr: "planted failure" }),
}));
mock.module("../tests/e2e/tmux-helpers", () => ({
  FAKE_GATEWAY_MODEL: "fake/model",
  fakeGatewayFinalText: () => "",
  fakeGatewayToolCall: () => "",
  startFakeGateway: () => ({
    baseUrl: "http://127.0.0.1:9",
    chatUrl: "http://127.0.0.1:9/v1/chat/completions",
    stop: () => {
      gatewayStops += 1;
    },
  }),
}));
const { measureKeys, saveLongSession } = await import("./resume_key_latency");

const roots: string[] = [];
const startedPids: number[] = [];

function scratchRoot(): string {
  const root = mkdtempSync(join(tmpdir(), "fx-resume-key-test-"));
  roots.push(root);
  return root;
}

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

test("saving the long session stops the fake gateway when fx ask fails", async () => {
  const root = scratchRoot();
  gatewayStops = 0;
  await expect(saveLongSession(join(root, "home"), root, 1)).rejects.toThrow("fx ask failed: planted failure");
  expect(gatewayStops).toBe(1);
});

test("measuring keys stops fx when a key never shows", async () => {
  const root = scratchRoot();
  const home = join(root, "home");
  mkdirSync(home);
  const pidFile = join(root, "fx.pid");
  // Stands in for fx: shows the last question, then never echoes a key,
  // with the terminal's own echo off as fx turns it off.
  const fakeFx = join(root, "fake-fx");
  writeFileSync(fakeFx, `#!/bin/sh\nstty -echo\necho $$ > '${pidFile}'\necho 'Question 1: read notes.txt.'\nexec sleep 600\n`);
  chmodSync(fakeFx, 0o755);
  await expect(measureKeys(home, root, "session-id", { fxBin: fakeFx, turns: 1, keyCount: 1 })).rejects.toThrow("key q never showed");
  const pid = Number(readFileSync(pidFile, "utf8").trim());
  startedPids.push(pid);
  expect(isRunning(pid)).toBe(false);
}, 30_000);
