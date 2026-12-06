#!/usr/bin/env node
// `node-child.mjs`, the start of every child process an SDK test waits on:
// a wait for a line fails as soon as the child is gone, naming how it ended,
// and no child outlives its test, whatever fails.
//
//   node sdk/tests/test-node-child.mjs
import { strict as assert } from "node:assert";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { startNodeChild } from "./node-child.mjs";

const helperUrl = new URL("./node-child.mjs", import.meta.url).href;

// A process that ended and waits for its parent to reap it still takes a
// signal, so on Linux a zombie counts as gone.
function alive(pid) {
  try {
    process.kill(pid, 0);
  } catch (error) {
    if (error.code === "ESRCH") return false;
    throw error;
  }
  if (process.platform !== "linux") return true;
  try {
    const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
    return stat.slice(stat.lastIndexOf(")") + 2, stat.lastIndexOf(")") + 3) !== "Z";
  } catch {
    return false;
  }
}

// A process that is not this one's child sends no event when it ends, so
// the test looks until it is gone, for at most `limitMs`.
async function goneWithin(pid, limitMs) {
  const deadline = performance.now() + limitMs;
  while (alive(pid)) {
    if (performance.now() > deadline) return false;
    await new Promise((resolveWait) => setTimeout(resolveWait, 10));
  }
  return true;
}

// A child that exits at once fails the wait at once, not at its limit.
{
  const child = startNodeChild(["-e", "process.exit(3)"], { label: "the quitter", waitMs: 10_000 });
  const started = performance.now();
  await assert.rejects(child.line("never"), /the quitter ended with code 3 before it printed/);
  assert.ok(performance.now() - started < 1_000, "the wait failed at the child's exit, well before its limit");
}

// So does a child that cannot load its script.
{
  const missing = fileURLToPath(new URL("./no-such-script.mjs", import.meta.url));
  const child = startNodeChild([missing], { stderr: "ignore", label: "the missing script" });
  const started = performance.now();
  await assert.rejects(child.jsonLine((message) => message.ready, "that it is ready"), /the missing script ended with code 1 before it printed that it is ready/);
  assert.ok(performance.now() - started < 1_000);
}

// A child that dies by a signal names it.
{
  const child = startNodeChild(["-e", "setInterval(() => {}, 1000)"], { label: "the sleeper" });
  const waited = child.line("never");
  child.proc.kill("SIGTERM");
  await assert.rejects(waited, /the sleeper ended by SIGTERM/);
}

// A line printed just before the child ends is found.
{
  const child = startNodeChild(["-e", "process.stdout.write(JSON.stringify({ last: 1 }))"], { label: "the last word" });
  assert.deepEqual(await child.jsonLine((message) => message.last, "its last line"), { last: 1 });
  assert.deepEqual(await child.exited, { code: 0, signal: null });
}

// A wait with nothing printed ends at its limit.
{
  const child = startNodeChild(["-e", "setInterval(() => {}, 1000)"], { label: "the silent one", waitMs: 50 });
  try {
    await assert.rejects(child.line("never"), /timed out after 50 ms waiting for the silent one/);
  } finally {
    await child.stop();
  }
}

// An error in the test stops its child in the finally: the child is gone.
{
  let pid = 0;
  await assert.rejects(async () => {
    const child = startNodeChild(["-e", "setInterval(() => {}, 1000)"], { label: "the held child" });
    pid = child.pid;
    try {
      throw new Error("a test step failed");
    } finally {
      await child.stop();
    }
  }, /a test step failed/);
  assert.ok(pid > 0);
  assert.equal(alive(pid), false, "the held child was stopped");
}

// A test process that dies with its child still running takes the child with it.
{
  const dir = mkdtempSync(join(tmpdir(), "libfx-node-child-"));
  try {
    const script = join(dir, "crashing-test.mjs");
    writeFileSync(script, `
      import { startNodeChild } from ${JSON.stringify(helperUrl)};
      const child = startNodeChild(["-e", "setInterval(() => {}, 1000)"]);
      process.stdout.write(JSON.stringify({ pid: child.pid }) + "\\n", () => { throw new Error("the test crashed"); });
    `);
    const parent = startNodeChild([script], { stderr: "ignore", label: "the crashing test" });
    const { pid } = await parent.jsonLine((message) => message.pid, "its child's pid");
    const ended = await parent.exited;
    assert.notEqual(ended.code, 0, "the test process crashed");
    assert.ok(await goneWithin(pid, 5_000), "its child did not outlive it");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

console.log("node child passed: a gone child fails its wait at once, and no child outlives its test");
