import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname } from "node:path";
import { shownFileState } from "./fixtures/shared-helpers";
import { psStateRuns, rethrowUnlessNothingFound } from "./tmux-helpers";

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

// Live (non-zombie) process IDs still in process group `pgid`.
//
// `pgrep -g` also matches `<defunct>` (`Z`) zombies that a parent (such as
// tmux < 3.6 with libutempter, tmux/tmux#4559) failed to reap after SIGKILL,
// so waiting for a killed process group filters out `Z` states through `ps`.
export function liveProcessGroupPids(pgid: number): number[] {
  if (!Number.isSafeInteger(pgid) || pgid <= 0) throw new Error(`not a process group id: ${pgid}`);
  let rawPids: string;
  try {
    rawPids = execFileSync("pgrep", ["-g", String(pgid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 10_000,
    });
  } catch (error) {
    rethrowUnlessNothingFound(error, `pgrep -g ${pgid}`);
    return [];
  }
  const pids = rawPids
    .split(/\s+/)
    .map(Number)
    .filter((pid) => Number.isSafeInteger(pid) && pid > 0);
  if (pids.length === 0) return [];
  let rawStates: string;
  try {
    rawStates = execFileSync("ps", ["-o", "pid=,stat=", "-p", pids.join(",")], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 10_000,
    });
  } catch (error) {
    rethrowUnlessNothingFound(error, `ps -o pid=,stat= -p ${pids.join(",")}`);
    return [];
  }
  const live: number[] = [];
  for (const line of rawStates.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const [pidText, stat] = trimmed.split(/\s+/);
    const pid = Number(pidText);
    if (!Number.isSafeInteger(pid) || pid <= 0 || !stat) continue;
    if (psStateRuns(stat)) live.push(pid);
  }
  return live;
}

let testGroup: number | undefined;

// The process group of this test process, which kill(2) reaches through pid 0.
function testProcessGroup(): number {
  testGroup ??= Number(execFileSync("ps", ["-o", "pgid=", "-p", String(process.pid)], { encoding: "utf8", timeout: 10_000 }).trim());
  return testGroup;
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
