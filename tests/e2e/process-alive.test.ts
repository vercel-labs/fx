// Tests for the process helpers the E2E tests share (`process-alive.ts`): the
// pids a test may signal, and the wait for a pid that a shell writes to a file.
import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { liveProcessGroupPids, pidWrittenTo, processAlive, signalableProcessId, signalProcess } from "./process-alive";

const folders: string[] = [];
const timers: ReturnType<typeof setTimeout>[] = [];
const children: number[] = [];

afterEach(() => {
  for (const timer of timers.splice(0)) clearTimeout(timer);
  for (const pid of children.splice(0)) if (processAlive(pid)) signalProcess(pid, "SIGKILL");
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
    // The folder shows a pid file that went to another name.
    await expect(pidWrittenTo(join(folder, "missing"), { timeoutMs: 100 })).rejects.toThrow('\nempty (0 characters): ""\nfirst-process (2 characters): "1\\n"');
  });

  test("throws a read error other than a missing file", async () => {
    const path = join(tempFolder(), "a-folder");
    mkdirSync(path);
    await expect(pidWrittenTo(path, { timeoutMs: 1_000 })).rejects.toThrow("EISDIR");
  });
});

describe("liveProcessGroupPids", () => {
  test("rejects invalid process group ids", () => {
    for (const bad of [0, -1, Number.NaN, 1.5, Infinity]) {
      expect(() => liveProcessGroupPids(bad)).toThrow(`not a process group id: ${bad}`);
    }
  });

  test("ignores an unreaped zombie left in the process group after SIGKILL", async () => {
    // A parent holds a SIGKILLed child unreaped via waitid(WNOWAIT), reproducing
    // the stranded zombie tmux < 3.6 with libutempter leaves when it drops SIGCHLD.
    const holder = spawn(
      "python3",
      [
        "-u",
        "-c",
        [
          "import os, subprocess, sys",
          "p = subprocess.Popen(['sleep', '60'], start_new_session=True)",
          "print(f'LIVE {p.pid}', flush=True)",
          "sys.stdin.readline()",
          "os.waitid(os.P_PID, p.pid, os.WEXITED | os.WNOWAIT)",
          "print('ZOMBIE', flush=True)",
          "sys.stdin.readline()",
          "p.wait()",
          "print('REAPED', flush=True)",
        ].join("\n"),
      ],
      { stdio: ["pipe", "pipe", "pipe"] },
    );
    if (holder.pid === undefined) throw new Error("python3 holder did not start");
    children.push(holder.pid);

    const lines: string[] = [];
    const waiters: Array<(line: string) => void> = [];
    let buf = "";
    holder.stdout.on("data", (chunk: Buffer) => {
      buf += chunk.toString("utf8");
      for (let nl = buf.indexOf("\n"); nl >= 0; nl = buf.indexOf("\n")) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        const resolve = waiters.shift();
        if (resolve) resolve(line);
        else lines.push(line);
      }
    });
    const nextLine = (): Promise<string> =>
      lines.length > 0 ? Promise.resolve(lines.shift()!) : new Promise((resolve) => waiters.push(resolve));

    const liveLine = await nextLine();
    expect(liveLine.startsWith("LIVE ")).toBe(true);
    const pgid = Number(liveLine.slice("LIVE ".length));
    expect(signalableProcessId(pgid)).toBe(true);
    children.push(pgid);

    expect(liveProcessGroupPids(pgid)).toEqual([pgid]);

    process.kill(-pgid, "SIGKILL");
    holder.stdin.write("wait-zombie\n");
    expect(await nextLine()).toBe("ZOMBIE");

    const psState = execFileSync("ps", ["-o", "pid=,stat=", "-p", String(pgid)], { encoding: "utf8", timeout: 10_000 }).trim();
    const [psPid, psStat] = psState.split(/\s+/);
    expect(Number(psPid)).toBe(pgid);
    expect(psStat?.startsWith("Z")).toBe(true);

    // On Linux (procps-ng), plain `pgrep -g` still lists the unreaped zombie,
    // which hung crashPane; BSD pgrep on macOS skips zombies and exits 1.
    if (process.platform === "linux") {
      const pgrepOut = execFileSync("pgrep", ["-g", String(pgid)], { encoding: "utf8", timeout: 10_000 }).trim();
      expect(pgrepOut.split(/\s+/).map(Number)).toContain(pgid);
    }
    expect(liveProcessGroupPids(pgid)).toEqual([]);

    holder.stdin.write("reap\n");
    expect(await nextLine()).toBe("REAPED");
    expect(liveProcessGroupPids(pgid)).toEqual([]);
  });

  test("keeps a stopped (T) process and a live child under a zombie group leader", async () => {
    const holder = spawn(
      "python3",
      [
        "-u",
        "-c",
        [
          "import os, signal, subprocess, sys",
          // Leader in its own process group spawns a child that shares its pgid.
          "leader = subprocess.Popen(['python3', '-c', 'import subprocess; c = subprocess.Popen([\"sleep\", \"60\"]); print(c.pid, flush=True); c.wait()'], start_new_session=True, stdout=subprocess.PIPE, text=True)",
          "child_pid = int(leader.stdout.readline().strip())",
          "print(f'READY {leader.pid} {child_pid}', flush=True)",
          "sys.stdin.readline()",
          "os.kill(child_pid, signal.SIGSTOP)",
          "os.kill(leader.pid, signal.SIGSTOP)",
          "os.waitid(os.P_PID, leader.pid, os.WSTOPPED | os.WNOWAIT)",
          "print('STOPPED', flush=True)",
          "sys.stdin.readline()",
          "os.kill(child_pid, signal.SIGCONT)",
          "os.kill(leader.pid, signal.SIGKILL)",
          "os.waitid(os.P_PID, leader.pid, os.WEXITED | os.WNOWAIT)",
          "print('ZOMBIE_LEADER', flush=True)",
          "sys.stdin.readline()",
          "os.kill(child_pid, signal.SIGKILL)",
          "leader.wait()",
          "print('DONE', flush=True)",
        ].join("\n"),
      ],
      { stdio: ["pipe", "pipe", "pipe"] },
    );
    if (holder.pid === undefined) throw new Error("python3 holder did not start");
    children.push(holder.pid);

    const lines: string[] = [];
    const waiters: Array<(line: string) => void> = [];
    let buf = "";
    holder.stdout.on("data", (chunk: Buffer) => {
      buf += chunk.toString("utf8");
      for (let nl = buf.indexOf("\n"); nl >= 0; nl = buf.indexOf("\n")) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        const resolve = waiters.shift();
        if (resolve) resolve(line);
        else lines.push(line);
      }
    });
    const nextLine = (): Promise<string> =>
      lines.length > 0 ? Promise.resolve(lines.shift()!) : new Promise((resolve) => waiters.push(resolve));

    const ready = await nextLine();
    expect(ready.startsWith("READY ")).toBe(true);
    const [, leaderStr, childStr] = ready.split(" ");
    const pgid = Number(leaderStr);
    const childPid = Number(childStr);
    expect(signalableProcessId(pgid)).toBe(true);
    expect(signalableProcessId(childPid)).toBe(true);
    children.push(pgid, childPid);

    // Stop the leader (T state): must still be reported as live.
    holder.stdin.write("stop\n");
    expect(await nextLine()).toBe("STOPPED");
    const stoppedStat = execFileSync("ps", ["-o", "stat=", "-p", String(pgid)], { encoding: "utf8", timeout: 10_000 }).trim();
    expect(stoppedStat.startsWith("T")).toBe(true);
    expect(liveProcessGroupPids(pgid).sort((a, b) => a - b)).toEqual([pgid, childPid].sort((a, b) => a - b));

    // Kill only the leader and hold it unreaped as Z while the child still runs.
    holder.stdin.write("kill-leader\n");
    expect(await nextLine()).toBe("ZOMBIE_LEADER");
    expect(liveProcessGroupPids(pgid)).toEqual([childPid]);

    holder.stdin.write("cleanup\n");
    expect(await nextLine()).toBe("DONE");
  });
});
