import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const here = import.meta.dir;
const readers = join(here, "tlc-readers.test.ts");
const toolchain = join(here, "tlc-toolchain.test.ts");
// Each test waits on a child bun test. A child that hangs fails this timeout, and
// bun kills the processes that a timed-out test left running.
setDefaultTimeout(70_000);

// A test that times out can be the last one in the process, which then ends before that
// test's finally runs; afterAll still runs, so it removes every folder this file made.
const made: string[] = [];
function tempFolder(): string {
  const folder = mkdtempSync(join(tmpdir(), "tlc-isolation-"));
  made.push(folder);
  return folder;
}
afterAll(() => {
  for (const folder of made) rmSync(folder, { recursive: true, force: true });
});

async function bunTest(files: string[], tmp: string, extra: string[] = []) {
  const proc = Bun.spawn([process.execPath, "test", ...files, ...extra], {
    cwd: process.cwd(),
    env: { ...process.env, TMPDIR: tmp, FX_SOUND: "0" },
    stdout: "pipe",
    stderr: "pipe",
  });
  try {
    const [stdout, stderr] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    return { exit: await proc.exited, output: `${stdout}${stderr}` };
  } finally {
    if (proc.exitCode === null) proc.kill();
  }
}

test("the readers file passes in a temp folder whose name has a quote and a space", async () => {
  const parent = tempFolder();
  const tmp = join(parent, "it's a temp dir");
  mkdirSync(tmp);
  try {
    const run = await bunTest([readers], tmp);
    expect(run.output).toMatch(/\b9 pass\b/);
    expect(run.output).toMatch(/\b0 fail\b/);
    expect(run.exit).toBe(0);
  } finally {
    rmSync(parent, { recursive: true, force: true });
  }
});

test("a run that selects no test leaves no tlc-readers folder behind", async () => {
  const tmp = tempFolder();
  try {
    await bunTest([readers], tmp, ["-t", "no-match-xyz"]);
    expect(readdirSync(tmp).filter((name) => name.startsWith("tlc-readers-"))).toEqual([]);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("the readers file leaves the toolchain environment and cache as it found them", async () => {
  const tmp = tempFolder();
  try {
    const run = await bunTest([readers, toolchain], tmp);
    expect(run.output).toMatch(/\b0 fail\b/);
    expect(run.exit).toBe(0);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test("the toolchain check passes when it runs before the readers file", async () => {
  const tmp = tempFolder();
  try {
    const run = await bunTest([toolchain, readers], tmp);
    expect(run.output).toMatch(/\b0 fail\b/);
    expect(run.exit).toBe(0);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});
