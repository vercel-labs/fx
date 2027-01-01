// Waits for the hook E2E tests. The process and pipe waits resolve on the event they name; `untilChange` polls
// its check with a limit (`waitForCondition`), because Bun's fs.watch can miss a write under load.
import { type ChildProcess, spawnSync } from "node:child_process";
import { createReadStream, existsSync, readFileSync } from "node:fs";
import { FILE_WAIT_TIMEOUT_MS, shownFileState, waitForCondition } from "./fixtures/shared-helpers";

// Resolves true once `child` has exited, and at once when it already has.
export function childExited(child: ChildProcess): Promise<boolean> {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve(true);
  return new Promise((resolve) => child.once("exit", () => resolve(true)));
}

// Creates a named pipe. A hook script opens it for writing with `exec 3> '<path>'`, so every process the
// script starts inherits fd 3.
export function makeFifo(path: string): void {
  const made = spawnSync("mkfifo", [path]);
  if (made.status !== 0) throw new Error(`mkfifo ${path} failed: ${made.stderr.toString()}`);
}

// Resolves true once every process that holds the pipe open for writing has exited, because a reader sees end
// of file only then. Call it before the hook starts: a writer's open waits for a reader.
export function untilWritersGone(fifo: string): Promise<boolean> {
  return new Promise((resolve, reject) => {
    const reader = createReadStream(fifo);
    reader.on("data", () => {});
    reader.on("end", () => resolve(true));
    reader.on("error", reject);
  });
}

// Resolves once `ready()` holds, which it checks every 25 ms, and fails after `timeoutMs` with what `dir`
// holds and `describe`, what the test waits for. It does not wait on `dir`'s change events: Bun can report a
// file's creation and not the write right after it, as a hook's `echo $$ > path` makes, so a check that ran
// between the two would never run again. It reads `dir` only for the failure, and never opens a fifo there.
export async function untilChange(
  dir: string,
  ready: () => boolean,
  timeoutMs = FILE_WAIT_TIMEOUT_MS,
  describe = "the state the test waits for",
): Promise<void> {
  if (await waitForCondition(ready, timeoutMs)) return;
  throw new Error(`${dir} did not show ${describe} within ${timeoutMs} ms. It holds:\n${shownFileState(dir)}`);
}

// Whether a hook's `echo $$ > path` has written its whole pid line, not only created the file.
export function pidWritten(path: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").endsWith("\n");
}
