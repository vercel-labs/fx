import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";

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
  testGroup ??= Number(execFileSync("ps", ["-o", "pgid=", "-p", String(process.pid)], { encoding: "utf8", timeout: 10_000 }).trim());
  return testGroup;
}

// Whether a test may signal `pid`: one real process, so kill(2) never takes it
// for a process group, and neither this test process nor the leader of its
// group.
export function signalableProcessId(pid: number): boolean {
  return Number.isSafeInteger(pid) && pid > 0 && pid !== process.pid && pid !== testProcessGroup();
}

// Sends `signal` to the one process `pid`. A pid that `signalableProcessId`
// refuses, such as the 0 of a pid file read too early, throws instead of
// reaching kill(2), which would send the signal to the test's whole process
// group.
export function signalProcess(pid: number, signal: NodeJS.Signals): void {
  if (!signalableProcessId(pid)) throw new Error(`refusing to signal ${pid}: not one process of the test's`);
  process.kill(pid, signal);
}

// The pid that a shell's `echo $$ > path` wrote. The shell creates the file
// before it writes the pid, and a read in between is empty, which `Number`
// reads as pid 0, so this waits for the whole line and a pid that
// `signalableProcessId` takes. `stale` is a pid that an earlier run wrote to
// the same file, which the wait passes over.
export async function pidWrittenTo(path: string, options: { stale?: number; timeoutMs?: number } = {}): Promise<number> {
  const deadline = Date.now() + (options.timeoutMs ?? 30_000);
  for (;;) {
    const text = existsSync(path) ? readFileSync(path, "utf8") : "";
    const pid = /^\d+\n$/.test(text) ? Number(text) : NaN;
    if (signalableProcessId(pid) && pid !== options.stale) return pid;
    if (Date.now() > deadline) throw new Error(`timed out waiting for a pid in ${path}; it holds ${JSON.stringify(text)}`);
    await Bun.sleep(25);
  }
}
