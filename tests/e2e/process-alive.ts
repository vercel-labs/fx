import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname } from "node:path";
import { shownFileState } from "./fixtures/shared-helpers";

// Whether the process `pid` still runs, for tests that check one.
//
// Signal 0 to pid 0 or a negative pid reaches a whole process group, which is
// always alive, and a pid that is not a number makes `process.kill` throw as
// if the process had ended. So a missing pid, such as `Number(null)` or a pid
// file read too early, would pass either check. Only a real pid is checked;
// anything else is a test bug and throws.
export function processAlive(pid: number): boolean {
  if (!Number.isSafeInteger(pid) || pid <= 0) throw new Error(`not a process id: ${pid}`);
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

// Whether any process in the group `pid` leads still runs. A hook that fx starts leads its own group, so its
// pid is the group id. A pid that is not a number throws, as `processAlive` does.
export function processGroupAlive(pid: number): boolean {
  if (!Number.isSafeInteger(pid) || pid <= 0) throw new Error(`not a process id: ${pid}`);
  try {
    process.kill(-pid, 0);
    return true;
  } catch {
    return false;
  }
}

let testGroup: number | undefined;

// The process group of this test process, which kill(2) reaches through pid 0.
function testProcessGroup(): number {
  testGroup ??= processGroupOf(process.pid);
  return testGroup;
}

// The process group of `pid`, as `ps` names it. A `ps` that fails, runs out
// of time, or names no group throws: its empty output would read as group 0
// or NaN, and `signalableProcessId` would then refuse no group at all
// (FXC-4339).
export function processGroupOf(pid: number): number {
  const output = execFileSync("ps", ["-o", "pgid=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 });
  const group = Number(output.trim());
  if (!Number.isSafeInteger(group) || group <= 0) throw new Error(`ps named no process group for ${pid}: ${JSON.stringify(output)}`);
  return group;
}

// The highest pid kill(2) takes: a pid_t is a signed 32-bit integer.
const MAX_PID = 2_147_483_647;

// Whether a test may signal `pid`: one real process, so kill(2) never takes it
// for a process group or for every process it may signal (-1), and neither
// the first process (1), this test process, nor the leader of its group.
export function signalableProcessId(pid: number): boolean {
  return Number.isSafeInteger(pid) && pid > 1 && pid <= MAX_PID && pid !== process.pid && pid !== testProcessGroup();
}

// Sends `signal` to the one process `pid`. A pid that `signalableProcessId`
// refuses, such as the 0 of a pid file read too early, throws instead of
// reaching kill(2), which would send the signal to the test's whole process
// group.
export function signalProcess(pid: number, signal: NodeJS.Signals): void {
  if (!signalableProcessId(pid)) throw new Error(`refusing to signal ${pid}: not one process of the test's`);
  process.kill(pid, signal);
}

// Sends SIGKILL to `pid`, a process the test started, if it still runs, for
// the test's cleanup. A process that ends between the check and the signal
// is gone, as the cleanup wants, so kill(2)'s ESRCH then passes; any other
// error throws (FXC-4339).
export function stopProcess(pid: number): void {
  if (!processAlive(pid)) return;
  try {
    signalProcess(pid, "SIGKILL");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
  }
}

// The pid that a shell's `echo $$ > path` wrote. The shell creates the file
// before it writes the pid, and a read in between is empty, which `Number`
// reads as pid 0, so this waits for the whole line and a pid that
// `signalableProcessId` takes. `stale` is a pid that an earlier run wrote to
// the same file, which the wait passes over.
export async function pidWrittenTo(path: string, options: { stale?: number; timeoutMs?: number } = {}): Promise<number> {
  const deadline = Date.now() + (options.timeoutMs ?? 30_000);
  for (;;) {
    const text = pidFileText(path);
    const pid = /^\d+\n$/.test(text) ? Number(text) : NaN;
    if (signalableProcessId(pid) && pid !== options.stale) return pid;
    if (Date.now() > deadline) {
      throw new Error(`timed out waiting for a pid in ${path}; it holds ${JSON.stringify(text)}; its folder holds:\n${shownFileState(dirname(path))}`);
    }
    await Bun.sleep(25);
  }
}

// What the pid file holds so far: nothing while the shell has not created it.
// A read, not a check for the file before it, so a file that goes away in
// between reads as nothing too, and any other error throws.
function pidFileText(path: string): string {
  try {
    return readFileSync(path, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return "";
    throw error;
  }
}
