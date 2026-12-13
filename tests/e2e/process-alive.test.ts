// Tests for the process helpers the E2E tests share (`process-alive.ts`): the
// pids a test may signal, and the wait for a pid that a shell writes to a file
// (FXC-4311).
import { afterEach, describe, expect, spyOn, test } from "bun:test";
import { spawn } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pidWrittenTo, processAlive, signalableProcessId, signalProcess, stopProcess } from "./process-alive";

const folders: string[] = [];
const timers: ReturnType<typeof setTimeout>[] = [];
const children: number[] = [];

afterEach(() => {
  for (const timer of timers.splice(0)) clearTimeout(timer);
  for (const pid of children.splice(0)) stopProcess(pid);
  for (const folder of folders.splice(0)) rmSync(folder, { recursive: true, force: true });
});

function tempFolder(): string {
  const folder = mkdtempSync(join(tmpdir(), "fx-process-alive-"));
  folders.push(folder);
  return folder;
}

// Writes `text` to `path` after `ms`, as a shell that runs late does.
function writeLater(path: string, text: string, ms: number): void {
  timers.push(setTimeout(() => writeFileSync(path, text), ms));
}

// A child of this test that sleeps until the test stops it.
function sleepingChild(): number {
  const child = spawn("sleep", ["60"], { stdio: "ignore" });
  if (child.pid === undefined) throw new Error("sleep did not start");
  children.push(child.pid);
  return child.pid;
}

// The process group of this test process, as `ps` names it. A `ps` that
// fails or runs out of time throws: its empty output would read as group 0,
// which the refusal test then checks in place of the test's own group.
function ownGroup(): number {
  const ps = Bun.spawnSync(["ps", "-o", "pgid=", "-p", String(process.pid)], { timeout: 5_000 });
  const group = Number(ps.stdout.toString().trim());
  if (!ps.success || !Number.isSafeInteger(group) || group <= 0) {
    throw new Error(
      `ps named no process group for ${process.pid}: exit code ${ps.exitCode}, signal ${ps.signalCode ?? "none"}, ` +
        `output ${JSON.stringify(ps.stdout.toString())}`,
    );
  }
  return group;
}

describe("signalableProcessId and signalProcess", () => {
  test("refuse each pid that kill(2) reads as more than one process, as the first process, or as the test's own", () => {
    // 0 and the negatives reach a process group, -1 every process the test
    // may signal, 1 is the first process, and a pid_t holds no more than
    // 2^31 - 1.
    const refused = [0, -1, -12345, Number.NaN, 1.5, Infinity, -Infinity, 1, 2 ** 31, process.pid, ownGroup()];
    for (const pid of refused) {
      expect([pid, signalableProcessId(pid)]).toEqual([pid, false]);
      expect(() => signalProcess(pid, "SIGKILL")).toThrow(`refusing to signal ${pid}`);
    }
  });

  test("signal one child of the test", async () => {
    const pid = sleepingChild();
    expect(signalableProcessId(pid)).toBe(true);
    signalProcess(pid, "SIGKILL");
    const deadline = Date.now() + 5_000;
    while (processAlive(pid) && Date.now() < deadline) await Bun.sleep(20);
    expect(processAlive(pid)).toBe(false);
  });
});

describe("pidWrittenTo", () => {
  test("waits for a file the shell has not created, then for its whole line", async () => {
    const path = join(tempFolder(), "pid");
    const pid = sleepingChild();
    // Missing, then empty as `>` leaves it, then the digits without the
    // line's end, then the whole line.
    writeLater(path, "", 100);
    writeLater(path, String(pid).slice(0, -1), 200);
    writeLater(path, String(pid), 300);
    writeLater(path, `${pid}\n`, 400);
    expect(await pidWrittenTo(path, { timeoutMs: 5_000 })).toBe(pid);
  });

  test("passes over the pid an earlier run wrote", async () => {
    const path = join(tempFolder(), "pid");
    const stale = sleepingChild();
    const fresh = sleepingChild();
    writeFileSync(path, `${stale}\n`);
    writeLater(path, `${fresh}\n`, 200);
    expect(await pidWrittenTo(path, { stale, timeoutMs: 5_000 })).toBe(fresh);
  });

  test("times out on a pid it may not signal, or on text that is no pid, and names what the file holds", async () => {
    const folder = tempFolder();
    for (const [name, text] of [
      ["missing", undefined],
      ["empty", ""],
      ["partial", "12345"],
      ["invalid", "abc\n"],
      ["zero", "0\n"],
      ["first-process", "1\n"],
      ["own", `${process.pid}\n`],
      ["too-large", `${2 ** 31}\n`],
      ["two-lines", "12345\n67890\n"],
    ] as const) {
      const path = join(folder, name);
      if (text !== undefined) writeFileSync(path, text);
      await expect(pidWrittenTo(path, { timeoutMs: 100 })).rejects.toThrow(
        `timed out waiting for a pid in ${path}; it holds ${JSON.stringify(text ?? "")}; its folder holds:\n`,
      );
    }
    // The folder shows a pid file that went to another name (FXC-4302).
    await expect(pidWrittenTo(join(folder, "missing"), { timeoutMs: 100 })).rejects.toThrow('\nempty (0 characters): ""\nfirst-process (2 characters): "1\\n"');
  });

  test("throws a read error other than a missing file", async () => {
    const path = join(tempFolder(), "a-folder");
    mkdirSync(path);
    await expect(pidWrittenTo(path, { timeoutMs: 1_000 })).rejects.toThrow("EISDIR");
  });
});

// FXC-4339: the test's own process group came from `ps` with no check, so a
// `ps` that printed nothing gave group 0, and the refusal of the test's own
// group refused nothing.
test("signalableProcessId throws when ps names no process group for the test", () => {
  const folder = tempFolder();
  mkdirSync(join(folder, "bin"));
  // A ps that succeeds and prints nothing.
  writeFileSync(join(folder, "bin", "ps"), "#!/bin/sh\nexit 0\n");
  chmodSync(join(folder, "bin", "ps"), 0o755);
  const helpers = join(import.meta.dir, "process-alive.ts");
  const probe = `import { signalableProcessId } from ${JSON.stringify(helpers)};
try { console.log("answered " + signalableProcessId(2)); } catch (error) { console.log("threw " + (error as Error).message); }`;
  const run = Bun.spawnSync([process.execPath, "-e", probe], {
    env: { PATH: `${join(folder, "bin")}:${process.env.PATH ?? "/usr/bin:/bin"}` },
    timeout: 10_000,
  });
  expect(run.stdout.toString().trim()).toMatch(/^threw ps named no process group for \d+: ""$/);
});

// FXC-4339: a cleanup that checked a process and then sent it SIGKILL threw
// ESRCH when the process ended in between, and skipped the rest of the
// cleanup. The spy stands in for kill(2), so no signal leaves this process.
describe("stopProcess", () => {
  test("passes ESRCH from a process that ended after the check, and throws any other error", () => {
    const pid = sleepingChild();
    for (const [code, throws] of [["ESRCH", false], ["EPERM", true]] as const) {
      const kill = spyOn(process, "kill").mockImplementation(((target: number, signal?: string | number) => {
        if (signal === undefined || signal === 0) return true;
        throw Object.assign(new Error(`kill ${target} ${String(signal)}: ${code}`), { code });
      }) as typeof process.kill);
      try {
        if (throws) expect(() => stopProcess(pid)).toThrow(code);
        else expect(() => stopProcess(pid)).not.toThrow();
        expect(kill.mock.calls.map(([target, signal]) => [target, signal])).toEqual([[pid, 0], [pid, "SIGKILL"]]);
      } finally {
        kill.mockRestore();
      }
    }
  });

  test("leaves a process that has ended alone", async () => {
    const child = spawn("true", { stdio: "ignore" });
    await new Promise((resolve) => child.once("exit", resolve));
    const kill = spyOn(process, "kill");
    try {
      stopProcess(child.pid!);
      expect(kill.mock.calls.map(([, signal]) => signal)).toEqual([0]);
    } finally {
      kill.mockRestore();
    }
  });
});
