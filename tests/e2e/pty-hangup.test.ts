// Tests for `fixtures/pty-hangup.ts`: the line it logs for each wait, and the note that names what ended
// the program, with a planted program in fx's place and short bounds.
import { afterEach, expect, spyOn, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runUntilTerminalHangsUp } from "./fixtures/pty-hangup";

const folders: string[] = [];

afterEach(() => {
  for (const folder of folders.splice(0)) rmSync(folder, { recursive: true, force: true });
});

// Prints the needle, then reads its terminal until the helper hangs it up.
const READY_THEN_READ = "printf 'READY\\n'\nwhile read -r _; do :; done";

/** Runs `body` as a shell program in fx's place, and returns the run and the lines the helper logged for it. */
async function plantedRun(name: string, body: string, bounds: { timeoutMs?: number; exitMs?: number } = {}) {
  const folder = mkdtempSync(join(tmpdir(), "fx-pty-hangup-test-"));
  folders.push(folder);
  const program = join(folder, name);
  // macOS's /bin/sh, bash 3.2, takes the terminal as its controlling terminal, so the hang-up would end it
  // with SIGHUP before it does what each test checks. It ignores SIGHUP, so only the closed terminal ends its read.
  writeFileSync(program, `#!/bin/sh\ntrap '' HUP\n${body}\n`, { mode: 0o700 });
  const log = spyOn(console, "log");
  try {
    const run = await runUntilTerminalHangsUp({
      fxBin: program,
      argv: [],
      cwd: folder,
      env: { PATH: process.env.PATH },
      needle: "READY",
      stdin: "pty",
      ...bounds,
    });
    const lines = log.mock.calls.map((call) => String(call[0])).filter((line) => line.startsWith(`pty-hangup: ${name} `));
    return { run, lines };
  } finally {
    log.mockRestore();
  }
}

test("a program that kills itself after the hang-up is named by its signal, not as the helper's kill", async () => {
  const { run, lines } = await plantedRun("own-sigkill", `${READY_THEN_READ}\nkill -9 $$`);
  expect(run).toMatchObject({ status: -9, killed: false, needleSeen: true });
  expect(lines).toHaveLength(2);
  expect(lines[0]).toMatch(/^pty-hangup: own-sigkill showed "READY" after \d+ ms$/);
  expect(lines[1]).toMatch(
    /^pty-hangup: own-sigkill ended -9 \d+ ms after its terminal closed, \d+ ms in all, ended by signal 9 \(SIGKILL\), which the helper did not send$/,
  );
}, 10_000);

test("a program that never exits is killed at the exit bound, and its line says the helper killed it", async () => {
  const { run, lines } = await plantedRun("never-exits", `${READY_THEN_READ}\nexec sleep 30`, { exitMs: 300 });
  expect(run).toMatchObject({ status: -9, killed: true, needleSeen: true });
  expect(lines).toHaveLength(2);
  expect(lines[0]).toMatch(/^pty-hangup: never-exits showed "READY" after \d+ ms$/);
  const end = /^pty-hangup: never-exits ended -9 (\d+) ms after its terminal closed, \d+ ms in all, killed: no exit within 0\.3 s$/.exec(lines[1]!);
  expect(end).not.toBeNull();
  expect(Number(end![1])).toBeGreaterThanOrEqual(300);
}, 10_000);

test("a program that ends before its needle is logged as ending before its terminal closed, with no kill", async () => {
  const { run, lines } = await plantedRun("ends-first", "exit 4");
  expect(run).toMatchObject({ status: 4, killed: false, needleSeen: false });
  expect(lines).toHaveLength(2);
  expect(lines[0]).toBe('pty-hangup: ends-first did not show "READY" before it ended');
  expect(lines[1]).toMatch(/^pty-hangup: ends-first ended 4 before its terminal closed, \d+ ms in all$/);
}, 10_000);

test("a needle that never shows is given up at its bound, and the program then ends on the hang-up", async () => {
  const { run, lines } = await plantedRun("no-needle", "while read -r _; do :; done", { timeoutMs: 300 });
  expect(run).toMatchObject({ status: 0, killed: false, needleSeen: false });
  expect(lines).toHaveLength(2);
  expect(lines[0]).toBe('pty-hangup: no-needle did not show "READY" within 0.3 s');
  expect(lines[1]).toMatch(/^pty-hangup: no-needle ended 0 \d+ ms after its terminal closed, \d+ ms in all$/);
}, 10_000);
