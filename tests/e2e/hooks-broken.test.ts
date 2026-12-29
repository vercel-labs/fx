// When a hook breaks, and what the user then sees, in a real `fx ask` turn.
// Each test proves one row of area B of the hooks behavior list, with its ID in the name.
import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { waitForCondition } from "./fixtures/shared-helpers";
import { expectHookRan, HOOK_TIMEOUT, HookWorld, type AskTurn, type HookEntry, type HookRun } from "./hook-harness";
import { processAlive, signalProcess } from "./process-alive";
import { fakeGatewayFinalText, fakeShellRun } from "./tmux-helpers";

const REASON = "rm is not allowed here";
const TIMEOUT_CAUSE = "it did not finish in 1 second";
const NON_UTF8_CAUSE = "its answer is not UTF-8 text";
const LONG_STDERR_LINE = "boom" + "x".repeat(10 * 1024 - "boom".length);
const LONG_STDERR_CAUSE = `it exited with code 2: ${LONG_STDERR_LINE.slice(0, 200)}...`;
const IF_BROKEN_VALUES = [undefined, "block", "continue"] as const;
type IfBroken = (typeof IF_BROKEN_VALUES)[number];

let world: HookWorld | undefined;
const ownedPids = new Set<number>();
const pidFiles: string[] = [];

function stopOwnedProcess(pid: number): void {
  if (!processAlive(pid)) return;
  try {
    signalProcess(pid, "SIGKILL");
  } catch {
    // The process ended between the check and the signal; it is gone, which cleanup wants.
  }
}

function readRecordedPid(path: string): number | null {
  try {
    const text = readFileSync(path, "utf8");
    if (!/^\d+\n$/.test(text)) return null;
    const pid = Number(text);
    return Number.isSafeInteger(pid) && pid > 0 ? pid : null;
  } catch {
    return null;
  }
}

function addPidsFromRecords(root: string): void {
  try {
    for (const name of readdirSync(join(root, "records"))) {
      if (!name.endsWith(".start")) continue;
      const pid = Number(name.split(".").at(-2));
      if (Number.isSafeInteger(pid) && pid > 0) ownedPids.add(pid);
    }
  } catch {
    // No records folder means no hook started, so there is no process to stop.
  }
}

afterEach(() => {
  if (world) addPidsFromRecords(world.top);
  for (const path of pidFiles.splice(0)) {
    const pid = readRecordedPid(path);
    if (pid !== null) ownedPids.add(pid);
  }
  if (world) {
    world.cleanup();
    world = undefined;
  }
  for (const pid of ownedPids) stopOwnedProcess(pid);
  ownedPids.clear();
});

function runTool(w: HookWorld) {
  return [fakeShellRun("call_1", `touch '${w.toolRan}'`), fakeGatewayFinalText("done")];
}

function writeNoStdinScript(w: HookWorld, id: string, body: string): string {
  const path = join(w.home, ".fx", `${id}.sh`);
  const base = join(w.top, "records", id);
  const now = `perl -MTime::HiRes=time -e 'printf "%.0f", time * 1000'`;
  writeFileSync(
    path,
    [
      "#!/bin/sh",
      `RUN='${base}'.$$`,
      `${now} > "$RUN.start"`,
      `finish() { code=$?; ${now} > "$RUN.end"; exit $code; }`,
      "trap finish EXIT",
      body,
      "",
    ].join("\n"),
  );
  chmodSync(path, 0o755);
  return path;
}

function blockedMessage(cause: string): string {
  return `Hook no-rm broke, so fx blocked shell: ${cause}.\nTo continue without it, run: fx hook disable no-rm`;
}

function continueMessage(id: string, cause: string): string {
  return `Hook ${id} could not run and fx continued without it: ${cause}`;
}

function expectBlockedMessage(turn: AskTurn, cause: string): void {
  expect(
    turn.messages.length,
    `hooks v2 is missing or wrong: expected the broken-hook message for PreToolUse hook no-rm, got ${JSON.stringify(turn.messages)}`,
  ).toBe(1);
  expect(
    turn.messages[0],
    `hooks v2 is missing or wrong: the blocked-hook message is not the exact message and cause: ${JSON.stringify(turn.messages[0])}`,
  ).toBe(blockedMessage(cause));
}

function expectContinueMessage(turn: AskTurn, id: string, cause: string): void {
  expect(
    turn.messages.length,
    `hooks v2 is missing or wrong: expected exactly one message for broken hook ${id}, got ${JSON.stringify(turn.messages)}`,
  ).toBe(1);
  expect(
    turn.messages[0],
    `hooks v2 is missing or wrong: the continued-hook message is not the exact message and cause: ${JSON.stringify(turn.messages[0])}`,
  ).toBe(continueMessage(id, cause));
}

type BrokenCase = {
  id: string;
  what: string;
  build: (w: HookWorld) => { entry: HookEntry; starts: boolean };
  expectedCause: string | ((w: HookWorld) => string);
  maxMessageLength?: number;
  processGone?: boolean;
  verify?: (w: HookWorld) => void;
};

function scriptCase(
  w: HookWorld,
  body: string,
  extra: Partial<HookEntry> = {},
): { entry: HookEntry; starts: boolean } {
  return { entry: { id: "no-rm", tool: "shell", command: w.script("no-rm", body), ...extra }, starts: true };
}

const BROKEN_CASES: BrokenCase[] = [
  {
    id: "B01",
    what: "exits 1",
    build: (w) => scriptCase(w, "exit 1"),
    expectedCause: "it exited with code 1",
  },
  {
    id: "B02",
    what: "exits 2 with text on stderr",
    build: (w) => scriptCase(w, "printf 'boom\\nsecond line\\n' >&2\nexit 2"),
    expectedCause: "it exited with code 2: boom",
  },
  {
    id: "B02",
    what: "exits 2 with a 10 KiB first stderr line and cuts its first line to 200 characters",
    build: (w) => scriptCase(w, `printf '%s\\nsecond line\\n' '${LONG_STDERR_LINE}' >&2\nexit 2`),
    expectedCause: LONG_STDERR_CAUSE,
    maxMessageLength: 500,
  },
  {
    id: "B03",
    what: "exits 1 and prints a valid allow",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":\"allow\"}'\nexit 1"),
    expectedCause: "it exited with code 1",
  },
  {
    id: "B04",
    what: "prints hello",
    build: (w) => scriptCase(w, "printf 'hello'"),
    expectedCause: "its answer is not one JSON object",
  },
  {
    id: "B05",
    what: "prints {}",
    build: (w) => scriptCase(w, "printf '{}'"),
    expectedCause: "its answer is empty",
  },
  {
    id: "B06",
    what: "prints two JSON objects",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":\"allow\"}{\"decision\":\"allow\"}'"),
    expectedCause: "its answer is not one JSON object",
  },
  {
    id: "B06a",
    what: "prints the same key twice",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":\"allow\",\"decision\":\"allow\"}'"),
    expectedCause: 'its answer has "decision" twice',
  },
  {
    id: "B07",
    what: "prints a decision that PreToolUse does not have",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":\"continue\",\"reason\":\"go on\"}'"),
    expectedCause: 'its answer cannot be "continue" here',
  },
  {
    id: "B07a",
    what: "prints another key with no decision",
    build: (w) => scriptCase(w, "printf '%s' '{\"reason\":\"go on\"}'"),
    expectedCause: 'its answer has no "decision"',
  },
  {
    id: "B07b",
    what: "prints a decision value that is not text",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":1}'"),
    expectedCause: 'its answer has a "decision" that is not text',
  },
  {
    id: "B08a",
    what: "prints deny with no reason",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":\"deny\"}'"),
    expectedCause: "its answer has no reason",
  },
  {
    id: "B08b",
    what: "prints deny with an empty reason",
    build: (w) => scriptCase(w, "printf '%s' '{\"decision\":\"deny\",\"reason\":\"\"}'"),
    expectedCause: "its answer has no reason",
  },
  {
    id: "B09",
    what: "prints an unknown key",
    build: (w) => scriptCase(w, "printf '%s' '{\"foo\":true}'"),
    expectedCause: 'its answer has an unknown key "foo"',
  },
  {
    id: "B10",
    what: "prints bytes that are not UTF-8",
    build: (w) => scriptCase(w, "printf '\\377\\376'"),
    expectedCause: NON_UTF8_CAUSE,
  },
  {
    id: "B11",
    what: "prints more than 1 MiB",
    build: (w) => scriptCase(w, "head -c 1048577 /dev/zero | tr '\\0' 'a'"),
    expectedCause: "it printed more than 1 MiB",
  },
  {
    id: "B12",
    what: "runs longer than its timeout of 1 second",
    build: (w) => scriptCase(w, "exec sleep 60", { timeout: 1 }),
    expectedCause: TIMEOUT_CAUSE,
    processGone: true,
  },
  {
    id: "B13",
    what: "ignores SIGTERM and runs longer than its timeout",
    build: (w) => {
      const proof = join(w.workspace, "survived-sigterm");
      return scriptCase(
        w,
        `trap '' TERM\nkill -TERM $$\nprintf 'alive after SIGTERM\\n' > '${proof}'\nexec sleep 60`,
        { timeout: 1 },
      );
    },
    expectedCause: TIMEOUT_CAUSE,
    processGone: true,
    verify: (w) => {
      const proof = join(w.workspace, "survived-sigterm");
      expect(existsSync(proof), "the hook did not record that it survived SIGTERM").toBe(true);
      expect(readFileSync(proof, "utf8")).toContain("alive after SIGTERM");
    },
  },
  {
    id: "B14",
    what: "is killed by a signal",
    build: (w) => scriptCase(w, "kill -9 $$"),
    expectedCause: "signal 9 stopped it",
    processGone: true,
  },
  {
    id: "B15",
    what: "names a program that does not exist",
    build: (w) => ({
      entry: { id: "no-rm", tool: "shell", command: join(w.workspace, "missing-hook-program") },
      starts: false,
    }),
    expectedCause: (w) => `fx cannot find ${join(w.workspace, "missing-hook-program")}`,
  },
  {
    id: "B16",
    what: "names a file that is not executable",
    build: (w) => {
      const path = join(w.workspace, "not-executable.sh");
      writeFileSync(path, "#!/bin/sh\nexit 0\n");
      chmodSync(path, 0o644);
      return { entry: { id: "no-rm", tool: "shell", command: path }, starts: false };
    },
    expectedCause: (w) => `${join(w.workspace, "not-executable.sh")} is not executable`,
  },
];

describe("[dev-experiment:hooks] when a hook breaks", () => {
  test("[B00] control: with no hook, the tool runs", async () => {
    const w = new HookWorld();
    world = w;
    const turn = await w.ask("Make the file.", runTool(w));
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(w.toolRan)).toBe(true);
    expect(turn.messages).toEqual([]);
  }, HOOK_TIMEOUT);

  for (const broken of BROKEN_CASES) {
    for (const ifBroken of IF_BROKEN_VALUES) {
      const label = ifBroken === undefined ? "not set" : `"${ifBroken}"`;
      test(`[${broken.id}] ${broken.what} (if_broken ${label})`, async () => {
        const w = new HookWorld();
        world = w;
        const built = broken.build(w);
        const entry: HookEntry = {
          ...built.entry,
          ...(ifBroken === undefined ? {} : { if_broken: ifBroken as Exclude<IfBroken, undefined> }),
        };
        w.writeOwn({ hooks: { PreToolUse: [entry] } });
        await w.trust();
        const turn = await w.ask("Make the file.", runTool(w));
        let runs: HookRun[] = [];
        if (built.starts) {
          runs = expectHookRan(w, "no-rm");
          for (const run of runs) ownedPids.add(run.pid);
        }
        const cause =
          typeof broken.expectedCause === "function" ? broken.expectedCause(w) : broken.expectedCause;
        if (ifBroken === "continue") {
          expectContinueMessage(turn, "no-rm", cause);
          expect(existsSync(w.toolRan), "the tool did not run, but if_broken continue must let it run").toBe(true);
        } else {
          expectBlockedMessage(turn, cause);
          expect(existsSync(w.toolRan), "the tool ran, but a broken PreToolUse hook must block it").toBe(false);
        }
        if (broken.maxMessageLength !== undefined) {
          expect(
            turn.messages[0]!.length,
            `the broken-hook message is too long (${turn.messages[0]!.length} chars): ${JSON.stringify(turn.messages[0])}`,
          ).toBeLessThan(broken.maxMessageLength);
        }
        expect(turn.code, turn.stderr).toBe(0);
        broken.verify?.(w);
        if (broken.processGone && built.starts) {
          for (const run of runs) {
            const gone = await waitForCondition(() => !processAlive(run.pid), 5_000);
            expect(gone, `the hook process ${run.pid} is still alive after the hook broke`).toBe(true);
            expect(processAlive(run.pid)).toBe(false);
          }
        }
      }, HOOK_TIMEOUT);
    }
  }

  test("[B09a] an empty additional_context on UserPromptSubmit gives no message and a normal turn", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: {
        UserPromptSubmit: [
          { id: "empty-note", command: w.script("empty-note", "printf '%s' '{\"additional_context\":\"\"}'") },
        ],
      },
    });
    await w.trust();
    const turn = await w.ask("Say hello.", [fakeGatewayFinalText("hello")]);
    const [run] = expectHookRan(w, "empty-note");
    ownedPids.add(run.pid);
    expect(turn.messages).toEqual([]);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(1);
    expect(turn.bodies[0]).toContain("Say hello.");
    expect(turn.json?.final_output ?? "").toContain("hello");
  }, HOOK_TIMEOUT);

  test("[B20] a deny with 10 MB on stderr is still a deny", async () => {
    const w = new HookWorld();
    world = w;
    const answer = JSON.stringify({ decision: "deny", reason: REASON });
    const body = `printf '%s' '${answer}'\nhead -c 10485760 /dev/zero | tr '\\0' 'e' >&2`;
    w.writeOwn({ hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: w.script("no-rm", body) }] } });
    await w.trust();
    const turn = await w.ask("Make the file.", runTool(w));
    const [run] = expectHookRan(w, "no-rm");
    ownedPids.add(run.pid);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
    expect(existsSync(w.toolRan)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies.length).toBeGreaterThanOrEqual(2);
    expect(turn.bodies[1]).toContain(REASON);
  }, HOOK_TIMEOUT);

  test("[B21] a deny with a child that holds stdout open answers within 1 second, and the child is gone", async () => {
    const w = new HookWorld();
    world = w;
    const childPidFile = join(w.workspace, "child.pid");
    pidFiles.push(childPidFile);
    const answer = JSON.stringify({ decision: "deny", reason: REASON });
    const body = [`printf '%s' '${answer}'`, "sleep 60 &", `echo $! > '${childPidFile}'`].join("\n");
    w.writeOwn({
      hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: w.script("no-rm", body), timeout: 30 }] },
    });
    await w.trust();
    const turn = await w.ask("Make the file.", runTool(w));
    const [run] = expectHookRan(w, "no-rm");
    ownedPids.add(run.pid);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
    expect(existsSync(w.toolRan)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
    const pidWritten = await waitForCondition(() => readRecordedPid(childPidFile) !== null, 5_000);
    expect(pidWritten, "the hook did not record the pid of its child").toBe(true);
    const childPid = readRecordedPid(childPidFile)!;
    ownedPids.add(childPid);
    expect(run.end, "the hook did not record its end time").not.toBeNull();
    expect(turn.times.length, "the model did not get the request after the deny").toBeGreaterThanOrEqual(2);
    const gap = turn.times[1]! - run.end!;
    expect(
      gap,
      `the deny answer came ${gap} ms after the hook ended (turn took ${turn.took} ms; hook timeout is 30 s)`,
    ).toBeLessThanOrEqual(1_000);
    expect(turn.took, `the turn took ${turn.took} ms with a 30 s hook timeout`).toBeLessThan(10_000);
    const childGone = await waitForCondition(() => !processAlive(childPid), 5_000);
    expect(childGone, `the hook's child process ${childPid} is still alive`).toBe(true);
    expect(processAlive(childPid)).toBe(false);
  }, HOOK_TIMEOUT);

  test("[B22] a hook that never reads 200 KB of stdin does not hang, and its answer counts", async () => {
    const w = new HookWorld();
    world = w;
    const answer = JSON.stringify({ decision: "deny", reason: REASON });
    const command = writeNoStdinScript(w, "no-rm", `printf '%s' '${answer}'`);
    w.writeOwn({ hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command }] } });
    await w.trust();
    const big = "x".repeat(200 * 1024);
    const turn = await w.ask("Run the long command.", [
      fakeShellRun("call_1", `# ${big}\ntouch '${w.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const [run] = expectHookRan(w, "no-rm");
    ownedPids.add(run.pid);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
    expect(existsSync(w.toolRan)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[B23] one hook denies while another breaks with continue, and the result is a deny", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "guard", tool: "shell", command: w.answers("guard", { decision: "deny", reason: REASON }) },
          { id: "broken", tool: "shell", command: w.script("broken", "exit 1"), if_broken: "continue" },
        ],
      },
    });
    await w.trust();
    const turn = await w.ask("Make the file.", runTool(w));
    const guardRuns = expectHookRan(w, "guard");
    const brokenRuns = expectHookRan(w, "broken");
    for (const run of [...guardRuns, ...brokenRuns]) ownedPids.add(run.pid);
    expect(turn.messages).toContain(`Hook guard blocked shell: ${REASON}`);
    expect(turn.messages).toContain(continueMessage("broken", "it exited with code 1"));
    expect(existsSync(w.toolRan)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[B23] a deny wins when another hook is over its own timeout and a third says nothing (T6)", async () => {
    const w = new HookWorld();
    world = w;
    const denyAnswer = JSON.stringify({ decision: "deny", reason: REASON });
    w.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "slow",
            tool: "shell",
            command: w.script("slow", "exec sleep 60"),
            timeout: 1,
            if_broken: "continue",
          },
          {
            id: "denier",
            tool: "shell",
            command: w.script("denier", `sleep 2\nprintf '%s' '${denyAnswer}'`),
            timeout: 5,
          },
          { id: "silent", tool: "shell", command: w.script("silent", "exit 0") },
        ],
      },
    });
    await w.trust();
    const turn = await w.ask("Make the file.", runTool(w));
    const [slowRun] = expectHookRan(w, "slow");
    const [denierRun] = expectHookRan(w, "denier");
    const [silentRun] = expectHookRan(w, "silent");
    for (const run of [slowRun!, denierRun!, silentRun!]) ownedPids.add(run.pid);
    expect(turn.messages.slice().sort()).toEqual(
      [continueMessage("slow", TIMEOUT_CAUSE), `Hook denier blocked shell: ${REASON}`].sort(),
    );
    expect(existsSync(w.toolRan)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies.length).toBeGreaterThanOrEqual(2);
    expect(turn.bodies[1]).toContain(REASON);
    expect(denierRun!.end, "the denying hook did not record its end").not.toBeNull();
    const denierTook = denierRun!.end! - denierRun!.start;
    expect(
      denierTook,
      `the denying hook ran ${denierTook} ms, not past the timed-out hook's 1 s timeout`,
    ).toBeGreaterThanOrEqual(1_500);
    const slowGone = await waitForCondition(() => !processAlive(slowRun!.pid), 5_000);
    expect(slowGone, `the timed-out hook process ${slowRun!.pid} is still alive`).toBe(true);
  }, HOOK_TIMEOUT);

  test("[B24] a UserPromptSubmit hook that breaks makes no model request and names the hook", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: { UserPromptSubmit: [{ id: "prompt-guard", command: w.script("prompt-guard", "exit 1") }] },
    });
    await w.trust();
    const turn = await w.ask("Say hello.", [fakeGatewayFinalText("never sent")]);
    const [run] = expectHookRan(w, "prompt-guard");
    ownedPids.add(run.pid);
    expect(turn.bodies).toHaveLength(0);
    expect(
      turn.messages.length,
      `hooks v2 is missing or wrong: expected one message for a broken UserPromptSubmit hook, got ${JSON.stringify(turn.messages)}`,
    ).toBe(1);
    expect(
      turn.messages[0],
      `hooks v2 is missing or wrong: the blocked-prompt message is not exact: ${JSON.stringify(turn.messages[0])}`,
    ).toBe(
      "Hook prompt-guard broke, so fx blocked your prompt: it exited with code 1.\nTo continue without it, run: fx hook disable prompt-guard",
    );
  }, HOOK_TIMEOUT);

  test("[B25] a PostToolUse hook that breaks shows exactly one message naming it and the cause, and the turn goes on", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: {
        PostToolUse: [{ id: "post-broke", tool: "shell", command: w.script("post-broke", "exec sleep 60"), timeout: 1 }],
      },
    });
    await w.trust();
    const turn = await w.ask("Make the file.", runTool(w));
    const [run] = expectHookRan(w, "post-broke");
    ownedPids.add(run.pid);
    expectContinueMessage(turn, "post-broke", TIMEOUT_CAUSE);
    expect(existsSync(w.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.json?.final_output ?? "").toContain("done");
    const gone = await waitForCondition(() => !processAlive(run.pid), 5_000);
    expect(gone, `the hook process ${run.pid} is still alive after its timeout`).toBe(true);
  }, HOOK_TIMEOUT);

  test("[B25] a Stop hook that breaks shows exactly one message naming it and the cause, and the turn goes on", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: {
        Stop: [{ id: "stop-broke", command: w.script("stop-broke", "exec sleep 60"), timeout: 1 }],
      },
    });
    await w.trust();
    const turn = await w.ask("Say goodbye.", [fakeGatewayFinalText("bye")]);
    const [run] = expectHookRan(w, "stop-broke");
    ownedPids.add(run.pid);
    expectContinueMessage(turn, "stop-broke", TIMEOUT_CAUSE);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(1);
    expect(turn.json?.final_output ?? "").toContain("bye");
    const gone = await waitForCondition(() => !processAlive(run.pid), 5_000);
    expect(gone, `the hook process ${run.pid} is still alive after its timeout`).toBe(true);
  }, HOOK_TIMEOUT);

  test("[B25] a SessionStart hook that breaks shows exactly one message naming it and the cause, and the turn goes on", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: {
        SessionStart: [{ id: "start-broke", command: w.script("start-broke", "exec sleep 60"), timeout: 1 }],
      },
    });
    await w.trust();
    const turn = await w.ask("Say hello.", [fakeGatewayFinalText("hello")]);
    const [run] = expectHookRan(w, "start-broke");
    ownedPids.add(run.pid);
    expectContinueMessage(turn, "start-broke", TIMEOUT_CAUSE);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(1);
    expect(turn.json?.final_output ?? "").toContain("hello");
    const gone = await waitForCondition(() => !processAlive(run.pid), 5_000);
    expect(gone, `the hook process ${run.pid} is still alive after its timeout`).toBe(true);
  }, HOOK_TIMEOUT);

  test("[B26] a SessionStart hook with non-UTF-8 output shows a message, and this turn and the next work", async () => {
    const w = new HookWorld();
    world = w;
    w.writeOwn({
      hooks: { SessionStart: [{ id: "start-bad", command: w.script("start-bad", "printf '\\377\\376'") }] },
    });
    await w.trust();
    const first = await w.ask("Say hello.", [fakeGatewayFinalText("first done")]);
    const [run] = expectHookRan(w, "start-bad");
    ownedPids.add(run.pid);
    expectContinueMessage(first, "start-bad", NON_UTF8_CAUSE);
    expect(first.code, first.stderr).toBe(0);
    expect(first.bodies.length).toBeGreaterThanOrEqual(1);
    expect(first.json?.final_output ?? "").toContain("first done");
    const sessionId = first.json?.session_id;
    expect(typeof sessionId, `the first turn returned no session id: ${first.stdout}`).toBe("string");
    expect(sessionId!.length).toBeGreaterThan(0);
    const second = await w.ask("And now?", [fakeGatewayFinalText("second done")], {
      flags: ["--yolo", "--resume", sessionId!],
    });
    expect(second.code, second.stderr).toBe(0);
    expect(second.bodies.length).toBeGreaterThanOrEqual(1);
    expect(second.json?.final_output ?? "").toContain("second done");
  }, HOOK_TIMEOUT);
});
