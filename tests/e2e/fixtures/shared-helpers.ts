import { expect } from "bun:test";
import { chmodSync, closeSync, constants, existsSync, fstatSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, statSync, writeFileSync, type Stats } from "node:fs";
import { dirname, join } from "node:path";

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

/** The text of `error` in a message that names several errors: its stack, which starts with its message, or its string form. */
function errorText(error: unknown): string {
  if (error instanceof Error && error.stack) return error.stack;
  return String(error);
}

/**
 * Runs `body`, then `cleanup`, also when `body` throws, as a try/finally does.
 * In a try/finally, a cleanup that throws replaces the body's error, and the
 * test shows the wrong cause. Here, when both throw, both are thrown in an
 * AggregateError, the body's first. Bun prints neither an AggregateError's
 * `errors` nor a `cause`, so its message holds the text of each (FXC-4448).
 */
export async function withCleanup(body: () => Promise<void>, cleanup: () => unknown): Promise<void> {
  let bodyFailure: { error: unknown } | undefined;
  try {
    await body();
  } catch (error) {
    bodyFailure = { error };
  }
  try {
    await cleanup();
  } catch (cleanupError) {
    if (!bodyFailure) throw cleanupError;
    throw new AggregateError(
      [bodyFailure.error, cleanupError],
      `the test failed, and then its cleanup failed too.\nThe test's error: ${errorText(bodyFailure.error)}\nThe cleanup's error: ${errorText(cleanupError)}`,
    );
  }
  if (bodyFailure) throw bodyFailure.error;
}

/**
 * Runs each step in order, also after one throws, then throws what failed:
 * the one error itself, or all of them in order in an AggregateError whose
 * message holds the text of each. A cleanup runs its steps through it, so a
 * step that throws, such as a session's kill(), skips no later step (R3.9).
 */
export async function runEveryStep(steps: ReadonlyArray<() => unknown>): Promise<void> {
  const failures: unknown[] = [];
  for (const step of steps) {
    try {
      await step();
    } catch (error) {
      failures.push(error);
    }
  }
  if (failures.length === 1) throw failures[0];
  if (failures.length > 1) {
    throw new AggregateError(failures, `${failures.length} cleanup steps failed:\n${failures.map(errorText).join("\n")}`);
  }
}

/**
 * Polls `check` until it passes or `timeoutMs` ends. Returns whether it
 * passed. A `signal` that aborts ends the wait at its next step with the
 * signal's reason.
 */
export async function waitForCondition(check: () => boolean, timeoutMs: number, stepMs = 25, signal?: AbortSignal): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    signal?.throwIfAborted();
    if (check()) return true;
    await Bun.sleep(stepMs);
  }
  signal?.throwIfAborted();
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
  /** Ends the wait at its next read when it aborts, as a test's `finally` does once the wait no longer matters. */
  signal?: AbortSignal;
};

/**
 * Resolves with the state at `path` once `ready` holds for it, and fails after
 * `timeoutMs` with what is there. The state of a file is its text; of a
 * folder, the names in it, one a line, sorted; of a fifo, a socket or a
 * device, its kind in parentheses, as `(a fifo)`, since opening one can wait
 * or fail; of a path the test cannot read, why, as `(unreadable: EACCES)`;
 * and of nothing, null. It reads the state every `pollMs`, as
 * `TmuxSession.waitForPane` reads the pane, and does
 * not wait on fs.watch events: under load, Bun can report a file's creation
 * and no event for a write right after it, or miss a rename right after a
 * create, so a check that ran between the two would never run again.
 */
export async function waitForFileState(
  path: string,
  ready: (state: string | null) => boolean,
  { timeoutMs = FILE_WAIT_TIMEOUT_MS, pollMs, describe = "the state the test waits for", signal }: FileWaitOptions = {},
): Promise<string | null> {
  let state: string | null = null;
  if (await waitForCondition(() => ready((state = readFileState(path))), timeoutMs, pollMs, signal)) return state;
  // With nothing there, its folder shows a file that went to another name.
  const folder = pathState(path) === null ? `\nIts folder holds:\n${shownFileState(dirname(path))}` : "";
  throw new Error(`${path} did not show ${describe} within ${timeoutMs} ms. It holds:\n${shownFileState(path)}${folder}`);
}

/**
 * Waits until something is at `path`, looking every `stepMs`, and fails after
 * `timeoutMs` with what its folder holds (`shownFileState`), so a file that
 * went to another name, or a folder that never filled, shows in the failure.
 * A `signal` that aborts ends the wait at its next look, as in
 * `waitForCondition`.
 */
export async function waitForPath(path: string, timeoutMs: number, stepMs = 25, signal?: AbortSignal): Promise<void> {
  if (await waitForCondition(() => existsSync(path), timeoutMs, stepMs, signal)) return;
  throw new Error(`Timed out after ${timeoutMs} ms waiting for ${path}; its folder holds:\n${shownFileState(dirname(path))}`);
}

/** The error code of a failed file call, such as `ENOENT`. */
function errorCode(error: unknown): string {
  return (error as NodeJS.ErrnoException)?.code ?? String(error);
}

/** Whether a failed file call means nothing is there, as for a file renamed away between two calls. */
function isGone(error: unknown): boolean {
  return ["ENOENT", "ENOTDIR"].includes(errorCode(error));
}

/** The kind of a path that is neither a file nor a folder. */
function specialKind(stats: Stats): string {
  if (stats.isFIFO()) return "a fifo";
  if (stats.isSocket()) return "a socket";
  if (stats.isCharacterDevice() || stats.isBlockDevice()) return "a device";
  return "a special file";
}

/** What is at a path: a file's text, a folder's names, or what else it is, such as `a fifo` or `unreadable: EACCES`. */
type PathState = { kind: "file"; text: string } | { kind: "folder"; names: string[] } | { kind: "other"; what: string };

/**
 * What is at `path`, or null for nothing. It never opens a fifo, a socket or
 * a device, and opens a file without waiting, so a read cannot hang.
 */
function pathState(path: string): PathState | null {
  let stats: Stats;
  try {
    stats = statSync(path);
  } catch (error) {
    return isGone(error) ? null : { kind: "other", what: `unreadable: ${errorCode(error)}` };
  }
  try {
    if (stats.isDirectory()) return { kind: "folder", names: readdirSync(path).sort() };
    if (!stats.isFile()) return { kind: "other", what: specialKind(stats) };
    // A path made a fifo after the stat must not make the open wait for a
    // writer, so it opens without waiting and reads only a regular file.
    const fd = openSync(path, constants.O_RDONLY | constants.O_NONBLOCK);
    try {
      const opened = fstatSync(fd);
      return opened.isFile() ? { kind: "file", text: readFileSync(fd, "utf8") } : { kind: "other", what: specialKind(opened) };
    } finally {
      closeSync(fd);
    }
  } catch (error) {
    // Gone between the stat and the read, as a file renamed away is.
    return isGone(error) ? null : { kind: "other", what: `unreadable: ${errorCode(error)}` };
  }
}

/** Whether `path` is a symbolic link, as one whose target is gone still is. */
function isLink(path: string): boolean {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

/** The state at `path`, as `waitForFileState` says. */
function readFileState(path: string): string | null {
  const state = pathState(path);
  if (state === null) return null;
  if (state.kind === "file") return state.text;
  if (state.kind === "folder") return state.names.join("\n");
  return `(${state.what})`;
}

/** A control character: C0, DEL, or C1, which a terminal can read as the start of an escape code. */
const CONTROL_CHARACTER = /[\u0000-\u001f\u007f-\u009f]/;

/**
 * `text` quoted as JSON, with DEL and the C1 controls escaped as well, since
 * JSON leaves them as they are, so no control character in it stays raw.
 */
function quoted(text: string): string {
  return JSON.stringify(text).replace(/[\u007f-\u009f]/g, (char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`);
}

/** A name as it is, or quoted when it holds a control character, so an escape code in a name shows and never reaches the log raw. */
function shownName(name: string): string {
  return CONTROL_CHARACTER.test(name) ? quoted(name) : name;
}

/**
 * What a failed wait shows: the end of the file, or each name in the folder
 * with the end of its text, or what else it is. Text is quoted (`quoted`),
 * so escape codes and a missing last newline show, and so is a name with a
 * control character in it (`shownName`). It opens no fifo or socket.
 */
export function shownFileState(path: string): string {
  const tail = (text: string) =>
    text.length > FILE_WAIT_SHOWN_CHARS ? `...${quoted(text.slice(-FILE_WAIT_SHOWN_CHARS))}` : quoted(text);
  const state = pathState(path);
  if (state === null) return "(nothing)";
  if (state.kind === "other") return `(${state.what})`;
  if (state.kind === "file") return tail(state.text);
  if (state.names.length === 0) return "(an empty folder)";
  return state.names.map((name) => {
    const entry = pathState(join(path, name));
    const shown = shownName(name);
    if (entry === null) return `${shown} (${isLink(join(path, name)) ? "a broken link" : "gone"})`;
    if (entry.kind === "folder") return `${shown}/`;
    if (entry.kind === "other") return `${shown} (${entry.what})`;
    return `${shown} (${entry.text.length} characters): ${tail(entry.text)}`;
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

/// `text` without its terminal escape sequences: each OSC, each whole CSI,
/// and every other ECMA-35 escape, such as ESC 7 or ESC ( B, whose final byte
/// can be below `@`. No byte of an escape is left as text (FXC-4133).
export function withoutEscapes(text: string): string {
  return text
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "")
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
    .replace(/\x1b[ -/]*[0-~]/g, "");
}
