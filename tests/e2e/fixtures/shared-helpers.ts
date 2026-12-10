import { expect } from "bun:test";
import { chmodSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

/** Whether this host can listen on the IPv6 loopback address, `[::1]` in a URL. A test that needs it skips without it. */
export function ipv6LoopbackAvailable(): boolean {
  try {
    Bun.serve({ hostname: "::1", port: 0, fetch: () => new Response("") }).stop(true);
    return true;
  } catch {
    return false;
  }
}

/** Writes an executable `#!/bin/sh` script under `<home>/helpers` and returns its path. */
export function installCommandHelper(home: string, name: string, scriptBody: string): string {
  const dir = join(home, "helpers");
  mkdirSync(dir, { recursive: true });
  const scriptPath = join(dir, name);
  writeFileSync(scriptPath, `#!/bin/sh\n${scriptBody}\n`);
  chmodSync(scriptPath, 0o755);
  return scriptPath;
}

/** Every regular file under `dir`, at any depth. */
export function collectFiles(dir: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir)) {
    const full = join(dir, entry);
    const st = statSync(full);
    if (st.isDirectory()) out.push(...collectFiles(full));
    else if (st.isFile()) out.push(full);
  }
  return out;
}

/** Polls `check` until it passes or `timeoutMs` ends. Returns whether it passed. */
export async function waitForCondition(check: () => boolean, timeoutMs: number, stepMs = 25): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return true;
    await Bun.sleep(stepMs);
  }
  return check();
}

/** How long `waitForFileState` waits by default, in milliseconds: below the time limit of every test that uses it. */
export const FILE_WAIT_TIMEOUT_MS = 20_000;

/** The most characters of each file a failed `waitForFileState` shows: the end, where a write that did not come would be. */
const FILE_WAIT_SHOWN_CHARS = 2_000;

export type FileWaitOptions = {
  /** How long to wait before the wait fails, in milliseconds. */
  timeoutMs?: number;
  /** How often to read the state, in milliseconds; `waitForCondition`'s step by default. */
  pollMs?: number;
  /** What the wait waits for, for its failure message. */
  describe?: string;
};

/**
 * Resolves with the state at `path` once `ready` holds for it, and fails after
 * `timeoutMs` with what is there. The state of a file is its text; of a
 * folder, the names in it, one a line, sorted; of nothing, null. It reads the
 * state every `pollMs`, as `TmuxSession.waitForPane` reads the pane, and does
 * not wait on fs.watch events: under load, Bun can report a file's creation
 * and no event for a write right after it, or miss a rename right after a
 * create, so a check that ran between the two would never run again.
 */
export async function waitForFileState(
  path: string,
  ready: (state: string | null) => boolean,
  { timeoutMs = FILE_WAIT_TIMEOUT_MS, pollMs, describe = "the state the test waits for" }: FileWaitOptions = {},
): Promise<string | null> {
  let state: string | null = null;
  if (await waitForCondition(() => ready((state = readFileState(path))), timeoutMs, pollMs)) return state;
  throw new Error(`${path} did not show ${describe} within ${timeoutMs} ms. It holds:\n${shownFileState(path)}`);
}

function readFileState(path: string): string | null {
  try {
    return isFolder(path) ? readdirSync(path).sort().join("\n") : readFileSync(path, "utf8");
  } catch {
    // Gone between the check and the read, as a file renamed away is.
    return null;
  }
}

function isFolder(path: string): boolean {
  try {
    return statSync(path).isDirectory();
  } catch {
    return false;
  }
}

/**
 * What a failed wait shows: the end of the file, or each name in the folder
 * with the end of its text. Text is quoted as JSON, so escape codes and a
 * missing last newline show.
 */
function shownFileState(path: string): string {
  const tail = (text: string) =>
    text.length > FILE_WAIT_SHOWN_CHARS ? `...${JSON.stringify(text.slice(-FILE_WAIT_SHOWN_CHARS))}` : JSON.stringify(text);
  const state = readFileState(path);
  if (state === null) return "(nothing)";
  if (!isFolder(path)) return tail(state);
  if (state === "") return "(an empty folder)";
  return state.split("\n").map((name) => {
    const entry = join(path, name);
    if (isFolder(entry)) return `${name}/`;
    const text = readFileState(entry);
    return text === null ? `${name} (gone)` : `${name} (${text.length} characters): ${tail(text)}`;
  }).join("\n");
}

/** Runs the system git in `cwd` and fails the test when it exits nonzero. Returns its stdout. */
export function runGit(cwd: string, args: string[]) {
  const result = Bun.spawnSync(["/usr/bin/git", ...args], {
    cwd,
    stdout: "pipe",
    stderr: "pipe",
  });
  expect(
    result.exitCode,
    `git ${args.join(" ")} failed: ${result.stderr.toString()}`,
  ).toBe(0);
  return result.stdout.toString();
}
