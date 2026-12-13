// Tests for the file waits the E2E tests share: `waitForFileState` and `shownFileState` in
// `fixtures/shared-helpers.ts`, and `untilChange` in `hooks-helpers.ts`. A wait that opens a fifo with
// readFileSync blocks the whole Bun process, so no test time limit can end it. The fifo cases run each wait in
// a child Bun process and kill it after CHILD_LIMIT_MS.
import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { shownFileState, waitForCondition, waitForFileState, waitForPath } from "./fixtures/shared-helpers";
import { pidWrittenTo } from "./process-alive";
import { makeFifo } from "./hooks-helpers";

const CHILD_LIMIT_MS = 10_000;

const folders: string[] = [];

afterEach(() => {
  for (const folder of folders.splice(0)) {
    chmodSync(folder, 0o700);
    rmSync(folder, { recursive: true, force: true });
  }
});

function tempFolder(): string {
  const folder = mkdtempSync(join(tmpdir(), "fx-file-waits-"));
  folders.push(folder);
  return folder;
}

// Whether this process can read a file it has no permission to read, as root or a process with
// CAP_DAC_OVERRIDE can. The unreadable cases cannot make a read fail then.
function readsWithoutPermission(): boolean {
  const folder = mkdtempSync(join(tmpdir(), "fx-file-waits-probe-"));
  try {
    const path = join(folder, "probe");
    writeFileSync(path, "probe");
    chmodSync(path, 0o000);
    try {
      readFileSync(path);
      return true;
    } catch {
      return false;
    }
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}

// The child runs one wait and prints its result as one JSON line. With a fourth argument, it first opens that
// fifo for reading and writing itself, so the fifo has a writer that never closes: a reader then opens it at
// once and waits for an end of file that never comes.
const CHILD_SCRIPT = `
import { openSync } from "node:fs";
import { waitForFileState } from ${JSON.stringify(join(import.meta.dir, "fixtures", "shared-helpers.ts"))};
import { untilChange } from ${JSON.stringify(join(import.meta.dir, "hooks-helpers.ts"))};
const [wait, path, heldFifo] = process.argv.slice(2);
if (heldFifo) openSync(heldFifo, "r+");
try {
  let state = null;
  if (wait === "file-state-never") await waitForFileState(path, () => false, { timeoutMs: 200, describe: "a pid file" });
  else if (wait === "file-state-any") state = await waitForFileState(path, (seen) => seen !== null, { timeoutMs: 200 });
  else if (wait === "until-change") await untilChange(path, () => false, 200, "a hook's pid file");
  else throw new Error("unknown wait " + wait);
  console.log(JSON.stringify({ ok: true, state }));
} catch (error) {
  console.log(JSON.stringify({ ok: false, message: String(error?.message ?? error) }));
}
process.exit(0);
`;

type ChildResult = { ok: boolean; state?: string | null; message?: string };

// Runs one wait of CHILD_SCRIPT in a child Bun process. Fails when the child does not end within
// CHILD_LIMIT_MS: the wait hung.
async function runWaitInChild(wait: string, path: string, heldFifo?: string): Promise<ChildResult> {
  const script = join(tempFolder(), "wait.ts");
  writeFileSync(script, CHILD_SCRIPT);
  const child = Bun.spawn([process.execPath, script, wait, path, ...(heldFifo ? [heldFifo] : [])], {
    env: { PATH: process.env.PATH ?? "", HOME: process.env.HOME ?? "" },
    stdout: "pipe",
    stderr: "pipe",
  });
  let killed = false;
  const limit = setTimeout(() => {
    killed = true;
    child.kill("SIGKILL");
  }, CHILD_LIMIT_MS);
  const [out, err] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
  await child.exited;
  clearTimeout(limit);
  if (killed) throw new Error(`the wait did not end within ${CHILD_LIMIT_MS} ms: it hung on the fifo`);
  if (child.exitCode !== 0) throw new Error(`the wait's process exited with ${child.exitCode}: ${err}`);
  const lines = out.trim().split("\n");
  return JSON.parse(lines[lines.length - 1]!) as ChildResult;
}

describe("file waits with a fifo", () => {
  test("a failed wait on a folder names a fifo with no writer and does not open it", async () => {
    const folder = tempFolder();
    writeFileSync(join(folder, "hook.log"), "started\n");
    makeFifo(join(folder, "pipe"));
    const result = await runWaitInChild("file-state-never", folder);
    expect(result.ok).toBe(false);
    expect(result.message).toContain("did not show a pid file within 200 ms");
    expect(result.message).toContain(`hook.log (8 characters): "started\\n"`);
    expect(result.message).toContain("pipe (a fifo)");
  }, CHILD_LIMIT_MS * 2);

  test("a failed wait on a folder names a fifo whose writer stays open", async () => {
    const folder = tempFolder();
    const fifo = join(folder, "pipe");
    makeFifo(fifo);
    const result = await runWaitInChild("file-state-never", folder, fifo);
    expect(result.ok).toBe(false);
    expect(result.message).toContain("pipe (a fifo)");
  }, CHILD_LIMIT_MS * 2);

  test("a wait on a fifo itself reads its kind, not its data", async () => {
    const fifo = join(tempFolder(), "pipe");
    makeFifo(fifo);
    expect(await runWaitInChild("file-state-any", fifo)).toEqual({ ok: true, state: "(a fifo)" });
    expect(await runWaitInChild("file-state-any", fifo, fifo)).toEqual({ ok: true, state: "(a fifo)" });
  }, CHILD_LIMIT_MS * 3);

  test("untilChange polls its check, and its failure names the fifo in the folder and what it waited for", async () => {
    const folder = tempFolder();
    const fifo = join(folder, "hook.pipe");
    makeFifo(fifo);
    for (const heldFifo of [undefined, fifo]) {
      const result = await runWaitInChild("until-change", folder, heldFifo);
      expect(result.ok).toBe(false);
      expect(result.message).toContain("did not show a hook's pid file within 200 ms");
      expect(result.message).toContain("hook.pipe (a fifo)");
    }
  }, CHILD_LIMIT_MS * 3);
});

describe("shownFileState", () => {
  test("shows each kind of path in a folder", async () => {
    const folder = tempFolder();
    writeFileSync(join(folder, "a.txt"), "line\n");
    mkdirSync(join(folder, "b"));
    makeFifo(join(folder, "c.pipe"));
    const listener = Bun.listen({ unix: join(folder, "d.sock"), socket: { data() {} } });
    try {
      expect(shownFileState(folder)).toBe([`a.txt (5 characters): "line\\n"`, "b/", "c.pipe (a fifo)", "d.sock (a socket)"].join("\n"));
      expect(shownFileState(join(folder, "d.sock"))).toBe("(a socket)");
      expect(await waitForFileState(join(folder, "d.sock"), (state) => state !== null, { timeoutMs: 200 })).toBe("(a socket)");
    } finally {
      listener.stop(true);
    }
    expect(shownFileState(join(folder, "b"))).toBe("(an empty folder)");
    expect(shownFileState(join(folder, "a.txt"))).toBe(`"line\\n"`);
    expect(shownFileState(join(folder, "missing"))).toBe("(nothing)");
  });

  test("shows only the end of a long file, and a link whose target is gone as a broken link", () => {
    const folder = tempFolder();
    const long = join(folder, "long.log");
    writeFileSync(long, `${"a".repeat(500)}${"b".repeat(2_000)}`);
    expect(shownFileState(long)).toBe(`...${JSON.stringify("b".repeat(2_000))}`);
    symlinkSync(join(folder, "removed"), join(folder, "link"));
    expect(shownFileState(folder)).toBe(["link (a broken link)", `long.log (2500 characters): ...${JSON.stringify("b".repeat(2_000))}`].join("\n"));
    // The wait reads a broken link as nothing, as existsSync does.
    expect(shownFileState(join(folder, "link"))).toBe("(nothing)");
  });

  // FXC-4344: a name with an escape code in it went into the failure text raw,
  // and JSON quoting left DEL and the C1 controls, such as the one-byte CSI, raw.
  test("quotes a name or text with a control character in it, so no escape code reaches the log raw", () => {
    const folder = tempFolder();
    writeFileSync(join(folder, "a\u001b[2Jred.txt"), "x");
    mkdirSync(join(folder, "b\u009b31m"));
    writeFileSync(join(folder, "c\u007f.log"), "tail\u009b2J");
    symlinkSync(join(folder, "removed"), join(folder, "d\u0007link"));
    writeFileSync(join(folder, "plain.txt"), "x");
    const shown = shownFileState(folder);
    expect(shown).toBe(
      [
        `"a\\u001b[2Jred.txt" (1 characters): "x"`,
        `"b\\u009b31m"/`,
        `"c\\u007f.log" (7 characters): "tail\\u009b2J"`,
        `"d\\u0007link" (a broken link)`,
        `plain.txt (1 characters): "x"`,
      ].join("\n"),
    );
    // Only the newlines between the entries are control characters.
    expect(shown.replaceAll("\n", "")).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
  });

  test.skipIf(readsWithoutPermission())("names a file or folder the test cannot read, not as gone", async () => {
    const folder = tempFolder();
    const file = join(folder, "secret.txt");
    writeFileSync(file, "hidden");
    chmodSync(file, 0o000);
    const closed = join(folder, "closed");
    mkdirSync(closed);
    chmodSync(closed, 0o000);
    try {
      expect(shownFileState(folder)).toBe(["closed (unreadable: EACCES)", "secret.txt (unreadable: EACCES)"].join("\n"));
      expect(await waitForFileState(file, (state) => state !== null, { timeoutMs: 200 })).toBe("(unreadable: EACCES)");
    } finally {
      chmodSync(closed, 0o700);
      chmodSync(file, 0o600);
    }
  });
});

describe("waitForFileState", () => {
  // FXC-4386: the pid wait and the path waits put the path in their first line,
  // and the pid wait the file's text, as they were, so DEL and the C1 controls
  // reached the log raw.
  test("a failed wait quotes a path or pid text with a control character in it", async () => {
    const folder = tempFolder();
    const pidPath = join(folder, "bad\u009b2J.pid");
    writeFileSync(pidPath, "bad\u009b2J\u007f");
    const failureOf = async (wait: Promise<unknown>): Promise<string> => {
      try {
        await wait;
      } catch (error) {
        return (error as Error).message;
      }
      throw new Error("the wait did not fail");
    };
    const failures = [
      await failureOf(pidWrittenTo(pidPath, { timeoutMs: 50 })),
      await failureOf(waitForFileState(pidPath, () => false, { timeoutMs: 50 })),
      await failureOf(waitForPath(join(folder, "never\u007f\u001b[2J"), 50)),
    ];
    // Only the newlines between their lines are control characters.
    for (const failure of failures) expect(failure.replaceAll("\n", "")).not.toMatch(/[\u0000-\u001f\u007f-\u009f]/);
    expect(failures[0]).toContain(`it holds "bad\\u009b2J\\u007f"`);
    expect(failures[2]).toContain(`waiting for "${folder}/never\\u007f\\u001b[2J"`);
  });

  test("reads a file's text, a folder's sorted names, and null for nothing", async () => {
    const folder = tempFolder();
    const file = join(folder, "z.txt");
    expect(await waitForFileState(file, (state) => state === null, { timeoutMs: 200 })).toBeNull();
    writeFileSync(file, "done\n");
    writeFileSync(join(folder, "a.txt"), "");
    expect(await waitForFileState(file, (state) => state === "done\n", { timeoutMs: 200 })).toBe("done\n");
    expect(await waitForFileState(folder, (state) => state !== null, { timeoutMs: 200 })).toBe("a.txt\nz.txt");
  });

  test("an aborted signal ends the wait with its reason", async () => {
    const folder = tempFolder();
    const stopWaiting = new AbortController();
    const started = Date.now();
    const wait = waitForFileState(join(folder, "never"), () => false, { timeoutMs: 10_000, signal: stopWaiting.signal });
    setTimeout(() => stopWaiting.abort(new Error("the test ended")), 50);
    await expect(wait).rejects.toThrow("the test ended");
    expect(Date.now() - started).toBeLessThan(5_000);
  });

  // FXC-4302: a wait for a file that never came showed only "(nothing)", not
  // the file that went to another name beside it.
  test("a failed wait on nothing also shows its folder, and a failed wait on a file does not", async () => {
    const folder = tempFolder();
    writeFileSync(join(folder, "other.txt"), "went elsewhere\n");
    const missing = join(folder, "wanted.txt");
    await expect(waitForFileState(missing, (state) => state !== null, { timeoutMs: 100, describe: "the file" })).rejects.toThrow(
      `${missing} did not show the file within 100 ms. It holds:\n(nothing)\nIts folder holds:\nother.txt (15 characters): "went elsewhere\\n"`,
    );
    const present = join(folder, "other.txt");
    const failed = waitForFileState(present, () => false, { timeoutMs: 100, describe: "more text" });
    await expect(failed).rejects.toThrow(`${present} did not show more text within 100 ms. It holds:\n"went elsewhere\\n"`);
    await expect(failed).rejects.not.toThrow("Its folder holds");
  });

  test("waitForCondition stops at once for a signal that already aborted", async () => {
    let checks = 0;
    const stopWaiting = new AbortController();
    stopWaiting.abort(new Error("already stopped"));
    await expect(waitForCondition(() => (checks += 1) > 100, 10_000, 25, stopWaiting.signal)).rejects.toThrow("already stopped");
    expect(checks).toBe(0);
  });
});

describe("waitForPath", () => {
  test("waits until something is at the path", async () => {
    const folder = tempFolder();
    const path = join(folder, "ready");
    setTimeout(() => writeFileSync(path, ""), 50);
    await waitForPath(path, 5_000, 10);
    mkdirSync(join(folder, "made"));
    await waitForPath(join(folder, "made"), 100);
  });

  test("fails after its limit with what the path's folder holds", async () => {
    const folder = tempFolder();
    writeFileSync(join(folder, "ready.tmp"), "half\n");
    const path = join(folder, "ready");
    await expect(waitForPath(path, 100)).rejects.toThrow(
      `Timed out after 100 ms waiting for ${path}; its folder holds:\nready.tmp (5 characters): "half\\n"`,
    );
    const empty = join(tempFolder(), "ready");
    await expect(waitForPath(empty, 100)).rejects.toThrow("its folder holds:\n(an empty folder)");
  });

  test("an aborted signal ends the wait with its reason", async () => {
    const stopWaiting = new AbortController();
    stopWaiting.abort(new Error("the test ended"));
    await expect(waitForPath(join(tempFolder(), "never"), 10_000, 25, stopWaiting.signal)).rejects.toThrow("the test ended");
  });
});
