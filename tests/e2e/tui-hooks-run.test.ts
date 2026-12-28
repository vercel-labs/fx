import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, runTeardown } from "../evals/eval-helpers";
import { expectHookRan, type HookEntry, type HookEvent, HookWorld, type HookRun } from "./hook-harness";
import { makeFifo, pidWritten, untilChange, untilWritersGone } from "./fixtures/wait-helpers";
import { liveProcessGroupPids, processAlive } from "./process-alive";
import { readSteps } from "../tla/drivers/hooks/steps";
import { rootSessionIds, savedText } from "./saved-sessions";
import { waitForCondition } from "./fixtures/shared-helpers";
import { visibleText } from "./tui-render-assertions";
import {
  composerContains,
  type FakeGatewayResponse,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  lastComposerLine,
  shellQuote,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const HOOK_WAIT = 15_000;
const TEST_TIMEOUT = 150_000;
const DENY_REASON = "rm is not allowed here";
const TRUST_NOTICE = "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder. Run /trust.";
const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";
const QUESTION_PROMPT = "Choose next step?";
const QUESTION_INPUT = {
  questions: [
    {
      question: QUESTION_PROMPT,
      options: [
        { label: "Inspect repo state", description: "Review local files first." },
        { label: "Run tests", description: "Start with verification." },
      ],
    },
  ],
};
const SHELL_PROMPT = "fx-shell$ ";
const APPLY_QUESTION = "Apply this change?";
const CHANGED_HOOK_MESSAGE = "Hook no-rm changed since you trusted it, so fx blocked shell.";

type Active = {
  session: TmuxSession;
  gateway: ReturnType<typeof startFakeGateway>;
};

type HeldHook = {
  command: string;
  release: string;
};

let active: Active | null = null;
const worlds: HookWorld[] = [];
const releaseFiles = new Set<string>();

afterEach(async () => {
  for (const path of releaseFiles) {
    try {
      writeFileSync(path, "");
    } catch {}
  }
  releaseFiles.clear();
  const steps: Array<readonly [string, () => void | Promise<void>]> = [];
  if (active) {
    const current = active;
    active = null;
    steps.push(["session.kill", () => current.session.kill()], ["gateway.stop", () => current.gateway.stop()]);
  }
  for (const world of worlds.splice(0)) {
    steps.push(["world.cleanup", () => world.cleanup()]);
  }
  if (steps.length > 0) await runTeardown(steps);
});

function makeWorld(settings: Record<string, unknown> = { experimental: { hooks: true } }): HookWorld {
  const world = new HookWorld(settings);
  worlds.push(world);
  return world;
}

function hookFile(event: HookEvent, hooks: HookEntry[]) {
  return { hooks: { [event]: hooks } };
}

function writeHook(world: HookWorld, where: "own" | "project", event: HookEvent, hooks: HookEntry[]): void {
  if (where === "own") world.writeOwn(hookFile(event, hooks));
  else world.writeProject(hookFile(event, hooks));
}

function tuiEnv(
  world: HookWorld,
  gateway: ReturnType<typeof startFakeGateway>,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    ...world.gatewayEnv(gateway),
    FX_DISABLE_KEYCHAIN: "1",
    FX_PERMISSION_MODE: "yolo",
    ...extra,
  };
}

async function startTui(
  world: HookWorld,
  responses: FakeGatewayResponse[] = [],
  extraEnv: Record<string, string | undefined> = {},
): Promise<Active> {
  const gateway = startFakeGateway(responses);
  const session = await TmuxSession.create({
    cwd: world.workspace,
    env: tuiEnv(world, gateway, extraEnv),
    isolated: true,
    width: 120,
    height: 40,
    stderrPath: join(world.top, "stderr.log"),
  });
  active = { session, gateway };
  await session.waitForComposer(TIMEOUT);
  return active;
}

async function stopActive(): Promise<void> {
  const current = active;
  active = null;
  if (!current) return;
  await runTeardown([
    ["session.kill", () => current.session.kill()],
    ["gateway.stop", () => current.gateway.stop()],
  ]);
}

async function waitForHook(world: HookWorld, id: string, timeout = HOOK_WAIT): Promise<HookRun> {
  await waitForCondition(() => world.runsOf(id).length > 0, timeout);
  const runs = expectHookRan(world, id, 1);
  return runs[0]!;
}

async function waitForHookRuns(world: HookWorld, id: string, times: number, timeout = HOOK_WAIT): Promise<HookRun[]> {
  await waitForCondition(() => world.runsOf(id).length >= times, timeout);
  return expectHookRan(world, id, times);
}

async function waitForHookStarted(world: HookWorld, id: string, timeout = HOOK_WAIT): Promise<void> {
  await waitForCondition(() => world.runsOf(id).length > 0, timeout);
  if (world.runsOf(id).length === 0) expectHookRan(world, id, 1);
}

async function waitHookEnd(world: HookWorld, id: string, timeout = HOOK_WAIT): Promise<void> {
  await untilChange(
    world.top,
    () => {
      const runs = world.runsOf(id);
      return runs.length > 0 && runs.every((run) => run.end !== null);
    },
    timeout,
    `the hook "${id}" to end`,
  );
}

function holdHook(world: HookWorld, id: string): HeldHook {
  const release = join(world.top, `${id}.release`);
  releaseFiles.add(release);
  const body = `while [ ! -e '${release}' ]; do sleep 0.05; done`;
  return { command: world.script(id, body), release };
}

function releaseHook(held: HeldHook): void {
  writeFileSync(held.release, "");
  releaseFiles.delete(held.release);
}

/// The text style that `label` is drawn in on a pane with its colors, or null while it does not show. The question
/// marks its selected option only by its style.
function styleOf(escapes: string, label: string): string | null {
  let style = "";
  let rest = escapes;
  while (rest.length > 0) {
    const sequence = /\x1b\[([0-9;:]*)m/.exec(rest);
    const text = sequence ? rest.slice(0, sequence.index) : rest;
    if (text.includes(label)) return style;
    if (!sequence) return null;
    const codes = sequence[1]!;
    style = codes === "" || codes === "0" ? "" : codes.startsWith("0;") ? codes.slice(2) : `${style};${codes}`;
    rest = rest.slice(sequence.index + sequence[0].length);
  }
  return null;
}

function normalizedHookRow(text: string, id: string): string {
  const line = text.split("\n").map((value) => value.trim()).find((value) => value.split(/\s+/).includes(id));
  if (!line) throw new Error(`no hook row for "${id}" in:\n${text}`);
  return line.slice(line.indexOf(id)).replace(/\s+/g, " ").trim();
}

function atShellPrompt(pane: string): boolean {
  return pane.split("\n").filter((line) => line.trim() !== "").at(-1)?.trim() === SHELL_PROMPT.trim();
}

function childOf(parentPid: number): number | null {
  let output = "";
  try {
    output = execFileSync("pgrep", ["-P", String(parentPid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 10_000,
    });
  } catch {
    return null;
  }
  const pids = output.trim().split(/\s+/).filter(Boolean).map(Number);
  return pids.length === 1 ? pids[0]! : null;
}

let ownGroup: number | undefined;

function processGroupOf(pid: number): number {
  const value = Number(
    execFileSync("ps", ["-o", "pgid=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim(),
  );
  if (!Number.isSafeInteger(value) || value <= 1) throw new Error(`not a process group id: ${value}`);
  return value;
}

function testProcessGroup(): number {
  ownGroup ??= processGroupOf(process.pid);
  return ownGroup;
}

function stopHookGroup(group: number | undefined, pids: Array<number | undefined>): void {
  if (group !== undefined && group !== testProcessGroup() && liveProcessGroupPids(group).length > 0) {
    try {
      process.kill(-group, "SIGKILL");
    } catch {}
  }
  for (const pid of pids) {
    if (pid !== undefined && pid > 1 && pid !== process.pid && processAlive(pid)) {
      try {
        process.kill(pid, "SIGKILL");
      } catch {}
    }
  }
}

async function hookTreeGone(
  pids: number[],
  group: number,
  pipeClosed: () => boolean,
  ms: number,
): Promise<{ gone: boolean; hookAlive: boolean; childAlive: boolean; grandchildAlive: boolean; groupLeft: number[] }> {
  const gone = await waitForCondition(
    () => pipeClosed() && pids.every((pid) => !processAlive(pid)) && liveProcessGroupPids(group).length === 0,
    ms,
    20,
  );
  return {
    gone,
    hookAlive: processAlive(pids[0]!),
    childAlive: processAlive(pids[1]!),
    grandchildAlive: processAlive(pids[2]!),
    groupLeft: liveProcessGroupPids(group),
  };
}

async function runG11(close: "exit" | "hup"): Promise<void> {
  const world = makeWorld();
  world.traceCheck.killed = true;
  const { pidFile, childPidFile, grandchildPidFile, pipeClosed } = await prepareTreeHook(world, "close-tree");
  const marker = join(world.workspace, "tool-marker");
  const gateway = startFakeGateway([
    fakeShellRun("call_1", `touch '${marker}'`),
    fakeGatewayFinalText("NEVER_SHOWN"),
  ]);
  const stderrPath = join(world.top, "fx-stderr.log");
  const session = await TmuxSession.create({
    cmd: "/bin/sh -i",
    cwd: world.workspace,
    isolated: true,
    width: 120,
    height: 40,
    env: { ...tuiEnv(world, gateway), PS1: SHELL_PROMPT, ENV: undefined },
  });
  active = { session, gateway };
  let hookGroup: number | undefined;
  let fxPid: number | undefined;
  let pid: number | undefined;
  let childPid: number | undefined;
  let grandchildPid: number | undefined;
  try {
    await session.waitForPane(atShellPrompt, TIMEOUT);
    const shellPid = session.processPid();
    await session.sendText(`${shellQuote(FX_BIN)} 2>${shellQuote(stderrPath)}`);
    await session.waitForComposer(TIMEOUT);
    expect(
      await waitForCondition(() => {
        fxPid = childOf(shellPid) ?? undefined;
        return fxPid !== undefined;
      }, HOOK_WAIT),
    ).toBe(true);
    await session.sendText("Run the guarded command.");
    const run = await waitForHook(world, "close-tree");
    pid = run.pid;
    hookGroup = processGroupOf(pid);
    await untilChange(
      world.workspace,
      () => pidWritten(pidFile) && pidWritten(childPidFile) && pidWritten(grandchildPidFile),
      TIMEOUT,
      "the hook's pids",
    );
    childPid = Number(readFileSync(childPidFile, "utf8").trim());
    grandchildPid = Number(readFileSync(grandchildPidFile, "utf8").trim());
    expect(Number(readFileSync(pidFile, "utf8").trim())).toBe(pid);
    const members = liveProcessGroupPids(hookGroup);
    expect(members).toContain(pid);
    expect(members).toContain(childPid);
    expect(members).toContain(grandchildPid);

    if (close === "exit") {
      session.sendLiteralImmediate("/exit");
      session.sendKeysImmediate(["Enter"]);
    } else {
      process.kill(fxPid!, "SIGHUP");
    }
    const stoppedPromise = hookTreeGone([pid, childPid, grandchildPid], hookGroup, pipeClosed, 1_000);
    const fxGonePromise = waitForCondition(() => !processAlive(fxPid!), 1_000, 20);
    const [stopped, fxGone] = await Promise.all([stoppedPromise, fxGonePromise]);
    expect(
      stopped,
      "every process of the hook must be gone within 1 second after fx closes",
    ).toEqual({ gone: true, hookAlive: false, childAlive: false, grandchildAlive: false, groupLeft: [] });
    expect(fxGone, "fx must be gone within 1 second after it closes").toBe(true);
    expect(existsSync(marker)).toBe(false);

    await session.waitForPane(atShellPrompt, TIMEOUT);
    await session.sendText(shellQuote(FX_BIN));
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/exit");
    await session.waitForPane(atShellPrompt, TIMEOUT);
  } finally {
    const known = pid ?? world.runsOf("close-tree")[0]?.pid;
    if (hookGroup === undefined && known !== undefined) {
      try {
        hookGroup = processGroupOf(known);
      } catch {}
    }
    stopHookGroup(hookGroup, [known, childPid, grandchildPid]);
    if (fxPid !== undefined && processAlive(fxPid)) {
      try {
        process.kill(fxPid, "SIGKILL");
      } catch {}
    }
  }
}

function expectFileApprovalLabels(pane: string): void {
  const one = pane.indexOf("1  Apply once");
  const two = pane.indexOf("2  Apply + allow ");
  const three = pane.indexOf("3  Don't apply");
  expect(one, `missing Apply once label in:\n${pane}`).toBeGreaterThanOrEqual(0);
  expect(two, `missing middle Apply label in:\n${pane}`).toBeGreaterThanOrEqual(0);
  expect(three, `missing Don't apply label in:\n${pane}`).toBeGreaterThanOrEqual(0);
  expect(one).toBeLessThan(two);
  expect(two).toBeLessThan(three);
}

async function waitForFileApproval(session: TmuxSession, required: string[] = []): Promise<string> {
  const pane = await session.waitForPane(
    (value) => value.includes(APPLY_QUESTION) && value.includes("esc cancel") && required.every((token) => value.includes(token)),
    TIMEOUT,
  );
  expectFileApprovalLabels(pane);
  return pane;
}

async function prepareTreeHook(
  world: HookWorld,
  id: string,
): Promise<{ pidFile: string; childPidFile: string; grandchildPidFile: string; pipeClosed: () => boolean }> {
  const fifo = join(world.workspace, `${id}.fifo`);
  const pidFile = join(world.workspace, `${id}.pid`);
  const childPidFile = join(world.workspace, `${id}.child.pid`);
  const grandchildPidFile = join(world.workspace, `${id}.grandchild.pid`);
  makeFifo(fifo);
  const command = world.script(
    id,
    [
      `exec 3> '${fifo}'`,
      `sleep 30 & echo $! > '${childPidFile}'`,
      `( exec 3>&- </dev/null >/dev/null 2>&1; sleep 30 & echo $! > '${grandchildPidFile}'; wait ) &`,
      `echo $$ > '${pidFile}'`,
      "wait",
    ].join("\n"),
  );
  writeHook(world, "own", "PreToolUse", [{ id, tool: "shell", command }]);
  await world.trust();
  let closed = false;
  untilWritersGone(fifo).then((value) => {
    closed = value;
  });
  return { pidFile, childPidFile, grandchildPidFile, pipeClosed: () => closed };
}

describe("[dev-experiment:hooks] the terminal", () => {
  test.skipIf(!tmuxAvailable())(
    "[G00] control: with no hook, a shell tool runs in the terminal",
    async () => {
      const world = makeWorld();
      const { session } = await startTui(world, [
        fakeShellRun("call_1", `touch '${world.toolRan}'`),
        fakeGatewayFinalText("CONTROL_DONE"),
      ]);
      await session.sendText("Make the file.");
      await session.waitForReplyAndTurnEnd("CONTROL_DONE", TIMEOUT);
      expect(existsSync(world.toolRan)).toBe(true);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G01] a PreToolUse deny shows the hook message on the screen and stops the tool",
    async () => {
      const world = makeWorld();
      writeHook(world, "own", "PreToolUse", [
        { id: "no-rm", tool: "shell", command: world.answers("no-rm", { decision: "deny", reason: DENY_REASON }) },
      ]);
      await world.trust();
      const { session } = await startTui(world, [
        fakeShellRun("call_1", `touch '${world.toolRan}'`),
        fakeGatewayFinalText("DENY_DONE"),
      ]);
      await session.sendText("Make the file.");
      await waitForHook(world, "no-rm");
      await session.waitForText(`Hook no-rm blocked shell: ${DENY_REASON}`, TIMEOUT);
      await session.waitForReplyAndTurnEnd("DENY_DONE", TIMEOUT);
      expect(existsSync(world.toolRan)).toBe(false);
      expectHookRan(world, "no-rm", 1);
    },
    TEST_TIMEOUT,
  );

  async function runG02(event: HookEvent, guard: boolean): Promise<void> {
    const world = makeWorld();
    const id = "slow";
    const held = holdHook(world, id);
    const entry: HookEntry = {
      id,
      command: held.command,
      ...(event === "PreToolUse" || event === "PostToolUse" ? { tool: "shell" } : {}),
    };
    writeHook(world, "own", event, [entry]);
    await world.trust();

    const responses: FakeGatewayResponse[] = event === "Notification"
      ? [fakeGatewayToolCall("question_1", "ask_user_question", QUESTION_INPUT), fakeGatewayFinalText("QUESTION_DONE")]
      : event === "PreToolUse" || event === "PostToolUse"
        ? [fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("TURN_DONE")]
        : [fakeGatewayFinalText("TURN_DONE")];

    const { session } = await startTui(world, responses, {
      FX_TEST_INPUT_LOOP_NETWORK_GUARD: guard ? "1" : undefined,
    });
    await session.sendText(event === "Notification" ? "Ask me a question." : "Run the turn.");
    await waitForHook(world, id);

    if (event === "Notification") {
      await session.waitForText(QUESTION_PROMPT, TIMEOUT);
      const styles = (escapes: string) => [styleOf(escapes, "Inspect repo state"), styleOf(escapes, "Run tests")];
      const before = styles(await session.waitForEscapes((escapes) => !styles(escapes).includes(null), TIMEOUT));
      expect(before[0], "the selected option must look different").not.toBe(before[1]);
      const started = Date.now();
      session.sendKeysImmediate(["Down"]);
      await session.waitForEscapes((escapes) => {
        const [first, second] = styles(escapes);
        return first !== null && first !== before[0] && second !== null && second !== before[1];
      }, 1_000);
      expect(Date.now() - started).toBeLessThanOrEqual(1_000);
      expect(world.runsOf(id)[0]?.end).toBeNull();
      releaseHook(held);
      await waitHookEnd(world, id);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("QUESTION_DONE", TIMEOUT);
    } else {
      const typed = `typed-during-${event.toLowerCase()}`;
      const started = Date.now();
      await session.sendLiteralText(typed);
      await session.waitForPane((pane) => composerContains(pane, typed), 1_000);
      expect(Date.now() - started).toBeLessThanOrEqual(1_000);
      expect(world.runsOf(id)[0]?.end).toBeNull();
      releaseHook(held);
      await waitHookEnd(world, id);
      await session.waitForReplyAndTurnEnd("TURN_DONE", TIMEOUT);
    }

    const steps = readSteps(world.trace);
    expect(steps.some((step) => step.step === "load"), "Q21: the trace has no load step").toBe(true);
    expect(steps.some((step) => step.step === "trust"), "Q21: the trace has no trust step").toBe(true);
    const looped = steps.filter((step) => step.loop === "yes");
    expect(looped, `Q21: a load or trust step ran on the input loop: ${looped.map((step) => step.line).join(", ")}`).toEqual([]);
    expectHookRan(world, id, 1);
    await stopActive();
  }

  for (const [event, label] of [
    ["PreToolUse", "PreToolUse"],
    ["PostToolUse", "PostToolUse"],
    ["UserPromptSubmit", "UserPromptSubmit"],
    ["Stop", "Stop"],
    ["SessionStart", "SessionStart"],
    ["Notification", "Notification"],
  ] as const) {
    test.skipIf(!tmuxAvailable())(
      `[G02] typing shows within 1 second while a ${label} hook runs, with and without the input-loop guard`,
      async () => {
        await runG02(event, true);
        await runG02(event, false);
      },
      TEST_TIMEOUT,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "[G03] Escape stops a running PreToolUse hook and its whole process group, and the tool does not run",
    async () => {
      const world = makeWorld();
      const { pidFile, childPidFile, grandchildPidFile, pipeClosed } = await prepareTreeHook(world, "tree");
      const marker = join(world.workspace, "tool-marker");
      const { session } = await startTui(world, [
        fakeShellRun("call_1", `touch '${marker}'`),
        fakeGatewayFinalText("NEVER_SHOWN"),
      ]);
      let hookGroup: number | undefined;
      let pid: number | undefined;
      let childPid: number | undefined;
      let grandchildPid: number | undefined;
      try {
        await session.sendText("Run the guarded command.");
        const run = await waitForHook(world, "tree");
        pid = run.pid;
        hookGroup = processGroupOf(pid);
        await untilChange(
          world.workspace,
          () => pidWritten(pidFile) && pidWritten(childPidFile) && pidWritten(grandchildPidFile),
          TIMEOUT,
          "the hook's pids",
        );
        childPid = Number(readFileSync(childPidFile, "utf8").trim());
        grandchildPid = Number(readFileSync(grandchildPidFile, "utf8").trim());
        expect(Number(readFileSync(pidFile, "utf8").trim())).toBe(pid);
        const members = liveProcessGroupPids(hookGroup);
        expect(members).toContain(pid);
        expect(members).toContain(childPid);
        expect(members).toContain(grandchildPid);
        await session.sendKeys("Escape");
        await session.waitForText("esc again to interrupt", TIMEOUT);
        session.sendKeysImmediate(["Escape"]);
        const stopped = hookTreeGone([pid, childPid, grandchildPid], hookGroup, pipeClosed, 1_000);
        await session.waitForText("What can fx do differently?", TIMEOUT);
        await session.waitForComposer(TIMEOUT);
        expect(
          await stopped,
          "every process of the stopped hook must be gone within 1 second",
        ).toEqual({ gone: true, hookAlive: false, childAlive: false, grandchildAlive: false, groupLeft: [] });
        expect(existsSync(marker)).toBe(false);
      } finally {
        const known = pid ?? world.runsOf("tree")[0]?.pid;
        if (hookGroup === undefined && known !== undefined) {
          try {
            hookGroup = processGroupOf(known);
          } catch {}
        }
        stopHookGroup(hookGroup, [known, childPid, grandchildPid]);
      }
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G04] permission_prompt runs the Notification hook with a message, and the question shows before the hook ends",
    async () => {
      const world = makeWorld({ experimental: { hooks: true }, permission_mode: "ask" });
      const held = holdHook(world, "notify");
      writeHook(world, "own", "Notification", [{ id: "notify", command: held.command }]);
      await world.trust();
      const { session } = await startTui(world, [
        fakeShellRun("perm_1", `touch '${world.toolRan}'`),
        fakeGatewayFinalText("PERMISSION_DONE"),
      ], { FX_PERMISSION_MODE: "ask" });
      await session.sendText("Try the command.");
      await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
      await waitForHook(world, "notify");
      expect(world.runsOf("notify")[0]?.end).toBeNull();
      releaseHook(held);
      await waitHookEnd(world, "notify");
      expect(await session.capturePane()).toContain(COMMAND_APPROVAL_PROMPT);
      const run = expectHookRan(world, "notify", 1)[0]!;
      const payload = JSON.parse(run.stdin);
      expect(payload.notification_type).toBe("permission_prompt");
      expect(typeof payload.message).toBe("string");
      expect(payload.message.length).toBeGreaterThan(0);
      expect(payload.message).toContain("shell");
      await session.sendKeys("3");
      await session.waitForReplyAndTurnEnd("PERMISSION_DONE", TIMEOUT);
      expect(existsSync(world.toolRan)).toBe(false);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G05] a question runs the Notification hook with notification_type question",
    async () => {
      const world = makeWorld();
      const held = holdHook(world, "notify");
      writeHook(world, "own", "Notification", [{ id: "notify", command: held.command }]);
      await world.trust();
      const { session } = await startTui(world, [
        fakeGatewayToolCall("question_1", "ask_user_question", QUESTION_INPUT),
        fakeGatewayFinalText("QUESTION_DONE"),
      ]);
      await session.sendText("Ask me a question.");
      await session.waitForText(QUESTION_PROMPT, TIMEOUT);
      await waitForHook(world, "notify");
      expect(world.runsOf("notify")[0]?.end).toBeNull();
      releaseHook(held);
      await waitHookEnd(world, "notify");
      expect(await session.capturePane()).toContain(QUESTION_PROMPT);
      const run = expectHookRan(world, "notify", 1)[0]!;
      const payload = JSON.parse(run.stdin);
      expect(payload.notification_type).toBe("question");
      expect(typeof payload.message).toBe("string");
      expect(payload.message.length).toBeGreaterThan(0);
      expect(payload.message).toContain(QUESTION_PROMPT);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("QUESTION_DONE", TIMEOUT);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G06] an invalid hook file shows its message, sends no model request, and keeps the typed prompt in the input box",
    async () => {
      const world = makeWorld();
      world.writeOwn(`{
  "hooks": {
    "PreToolUse": [],
    "PreToolUse": []
  }
}`);
      const { session, gateway } = await startTui(world, [fakeGatewayFinalText("AFTER_FIX")]);
      const typed = "KEEP_THIS_PROMPT";
      const firstLine = 'fx cannot read ~/.fx/hooks.json: line 4 has "PreToolUse" twice.';
      const secondLine = "Fix the file, or turn hooks off: fx config unset experimental.hooks";
      await session.sendText(typed);
      try {
        await session.waitForPane(
          (pane) => pane.includes(firstLine) && pane.includes(secondLine) && (lastComposerLine(pane)?.includes(typed) ?? false),
          HOOK_WAIT,
        );
      } catch (error) {
        throw new Error(`hooks v2 is missing: the TUI did not show the invalid hook file message and keep the prompt: ${error}`);
      }
      expect(gateway.requests).toHaveLength(0);
      world.writeOwn({ hooks: {} });
      expect(lastComposerLine(await session.capturePane())?.includes(typed)).toBe(true);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("AFTER_FIX", TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain(typed);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G07] a new project hook shows the message ending in Run /trust., waits, then runs after /trust yes",
    async () => {
      const world = makeWorld();
      const firstTool = join(world.workspace, "first-tool-ran");
      const previewTool = join(world.workspace, "preview-tool-ran");
      const trustedTool = join(world.workspace, "trusted-tool-ran");
      writeHook(world, "project", "PreToolUse", [
        { id: "no-rm", tool: "shell", command: world.answers("no-rm", { decision: "deny", reason: DENY_REASON }) },
      ]);
      const listed = await world.fx(["hook", "list"]);
      expect(listed.code, listed.stderr).toBe(0);
      expect(listed.stdout, `fx hook list did not read the v2 project hook; hooks v2 is missing: ${listed.stdout}`).toContain("no-rm");

      const { session } = await startTui(world, [
        fakeShellRun("shell_untrusted_1", `touch '${firstTool}'`),
        fakeGatewayFinalText("FIRST_ANSWER"),
        fakeShellRun("shell_preview_2", `touch '${previewTool}'`),
        fakeGatewayFinalText("PREVIEW_ANSWER"),
        fakeShellRun("shell_trusted_3", `touch '${trustedTool}'`),
        fakeGatewayFinalText("SECOND_ANSWER"),
      ]);
      await session.sendText("First prompt.");
      try {
        await session.waitForScrollbackText(TRUST_NOTICE, HOOK_WAIT);
      } catch (error) {
        throw new Error(`hooks v2 is missing: the new project hook trust message did not show: ${error}`);
      }
      expect(TRUST_NOTICE.endsWith("Run /trust.")).toBe(true);
      expect(world.runsOf("no-rm")).toHaveLength(0);
      await session.waitForReplyAndTurnEnd("FIRST_ANSWER", TIMEOUT);
      expect(existsSync(firstTool)).toBe(true);
      expect(world.runsOf("no-rm")).toHaveLength(0);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/trust");
      await session.waitForText("Run /trust yes to trust this folder.", TIMEOUT);
      expect(existsSync(world.trustFile)).toBe(false);
      expect(world.runsOf("no-rm")).toHaveLength(0);
      await session.sendText("Before yes.");
      await session.waitForReplyAndTurnEnd("PREVIEW_ANSWER", TIMEOUT);
      expect(existsSync(previewTool)).toBe(true);
      expect(world.runsOf("no-rm")).toHaveLength(0);
      expect(existsSync(world.trustFile)).toBe(false);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/trust yes");
      await session.waitForText("Trusted this folder. Its hooks run from now on.", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("After yes.");
      await waitForHook(world, "no-rm");
      await session.waitForText(`Hook no-rm blocked shell: ${DENY_REASON}`, TIMEOUT);
      await session.waitForReplyAndTurnEnd("SECOND_ANSWER", TIMEOUT);
      expect(existsSync(trustedTool)).toBe(false);
      expectHookRan(world, "no-rm", 1);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G08] /hook shows the same full hook rows and all four states as fx hook list",
    async () => {
      const world = makeWorld();
      const initial = {
        hooks: {
          PreToolUse: [
            { id: "runs-hook", tool: "shell", command: "true" },
            { id: "changed-hook", tool: "shell", command: "echo v1" },
          ],
          Stop: [{ id: "disabled-hook", command: "false" }],
        },
      };
      world.writeProject(initial);
      await world.trust();
      const listedInitial = await world.fx(["hook", "list"]);
      expect(
        listedInitial.stdout,
        `fx hook list did not read the v2 hooks; hooks v2 is missing: ${listedInitial.stdout}`,
      ).toContain("runs-hook");
      const disabled = await world.fx(["hook", "disable", "disabled-hook"]);
      expect(disabled.code, disabled.stderr).toBe(0);
      world.writeProject({
        hooks: {
          PreToolUse: [
            { id: "runs-hook", tool: "shell", command: "true" },
            { id: "changed-hook", tool: "shell", command: "echo v2" },
          ],
          Stop: [{ id: "disabled-hook", command: "false" }],
          UserPromptSubmit: [{ id: "waits-hook", command: "echo hi" }],
        },
      });

      const listed = await world.fx(["hook", "list"]);
      expect(listed.code, listed.stderr).toBe(0);
      const expectedStates: Record<string, string> = {
        "runs-hook": "runs",
        "waits-hook": "waits for trust",
        "changed-hook": "changed",
        "disabled-hook": "disabled",
      };
      for (const [id, state] of Object.entries(expectedStates)) {
        const row = normalizedHookRow(listed.stdout, id);
        expect(row, `fx hook list row for ${id}`).toContain(state);
      }

      const { session } = await startTui(world, []);
      await session.sendText("/hook");
      await session.waitForPane(
        (pane) => Object.keys(expectedStates).every((id) => pane.includes(id)),
        TIMEOUT,
      );
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      for (const [id, state] of Object.entries(expectedStates)) {
        const listRow = normalizedHookRow(listed.stdout, id);
        const screenRow = normalizedHookRow(scrollback, id);
        expect(screenRow, `/hook row for ${id} must match fx hook list`).toBe(listRow);
        expect(screenRow).toContain(state);
      }
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G09] a UserPromptSubmit deny shows its reason and sends no model request",
    async () => {
      const world = makeWorld();
      const reason = "PROMPT_BLOCKED_REASON";
      writeHook(world, "own", "UserPromptSubmit", [
        { id: "deny-prompt", command: world.answers("deny-prompt", { decision: "deny", reason }) },
      ]);
      await world.trust();
      const { session, gateway } = await startTui(world, [fakeGatewayFinalText("NEVER_SHOWN")]);
      writeFileSync(join(world.workspace, "pic.png"), readFileSync(join(import.meta.dirname, "fixtures", "favicon.png")));
      await session.sendText(`/image ${join(world.workspace, "pic.png")}`);
      await session.waitForText("attached image: pic.png", TIMEOUT);
      await session.sendText("Blocked prompt.");
      await waitForHook(world, "deny-prompt");
      await session.waitForText(reason, TIMEOUT);
      expect(gateway.requests).toHaveLength(0);
      expectHookRan(world, "deny-prompt", 1);
      const store = join(world.home, ".fx", "sessions", "v2");
      const saved = existsSync(store) ? rootSessionIds(world.home).map((id) => savedText(world.home, id)).join("\n") : "";
      expect(saved, "a denied prompt must not be saved").not.toContain("Blocked prompt.");
      await session.waitForComposer(TIMEOUT);
      await session.sendKeys("Up");
      const recalled = await session.waitForPane(
        (pane) => lastComposerLine(pane)?.includes("Blocked prompt.") ?? false,
        TIMEOUT,
      );
      expect(recalled, "Up must recall a denied prompt with its image").toContain("[Image 1]");
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G10] a Stop hook that answers continue makes the agent go on and shows its next answer",
    async () => {
      const world = makeWorld();
      const once = join(world.top, "stop-once");
      const reason = "KEEP_GOING_REASON";
      const command = world.script(
        "continue-once",
        `if [ ! -f '${once}' ]; then touch '${once}'; printf '%s' '{"decision":"continue","reason":"${reason}"}'; fi`,
      );
      writeHook(world, "own", "Stop", [{ id: "continue-once", command }]);
      await world.trust();
      const { session, gateway } = await startTui(world, [
        fakeGatewayFinalText("FIRST_ANSWER"),
        fakeGatewayFinalText("SECOND_ANSWER"),
      ]);
      await session.sendText("Keep working.");
      await session.waitForText("FIRST_ANSWER", TIMEOUT);
      await waitForHookStarted(world, "continue-once");
      await session.waitForReplyAndTurnEnd("SECOND_ANSWER", TIMEOUT);
      expect(gateway.requests).toHaveLength(2);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("FIRST_ANSWER");
      expect(scrollback).toContain("SECOND_ANSWER");
      await waitForHookRuns(world, "continue-once", 2);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G11] closing fx with /exit while a hook runs stops the whole process group and leaves the terminal working",
    async () => {
      await runG11("exit");
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G11] closing fx with SIGHUP while a hook runs stops the whole process group and leaves the terminal working",
    async () => {
      await runG11("hup");
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G12] after an HTTP 400 model error the error shows, Esc clears it, and the next prompt runs its hooks",
    async () => {
      const world = makeWorld();
      writeHook(world, "own", "UserPromptSubmit", [{ id: "prompt-log", command: world.script("prompt-log") }]);
      await world.trust();
      const { session, gateway } = await startTui(world, [
        Response.json({ error: { message: "bad request" } }, { status: 400 }),
        fakeGatewayFinalText("SECOND_DONE"),
      ]);
      await session.sendText("First prompt.");
      await waitForHook(world, "prompt-log");
      await session.waitForText("The provider rejected this request · press Esc", TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes("The provider rejected this request · press Esc"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Second prompt.");
      await waitForHookRuns(world, "prompt-log", 2);
      await session.waitForReplyAndTurnEnd("SECOND_DONE", TIMEOUT);
      expect(gateway.requests).toHaveLength(2);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G14a] [guard] an agent write_file or edit_file of .fx/hooks.json asks first, writes nothing on no, and writes the edit on yes",
    async () => {
      const world = makeWorld();
      const initial = { hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: "echo OLD" }] } };
      const edited = { hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: "echo NEW" }] } };
      const initialText = JSON.stringify(initial, null, 2);
      const editedText = JSON.stringify(edited, null, 2);
      world.writeProject(initial);
      await world.trust();
      const { session } = await startTui(world, [
        fakeGatewayToolCall("edit_1", "write_file", { path: ".fx/hooks.json", content: editedText }),
        fakeGatewayFinalText("NO_DONE"),
        fakeGatewayToolCall("edit_2", "edit_file", {
          path: ".fx/hooks.json",
          old_string: '"echo OLD"',
          new_string: '"echo NEW"',
        }),
        fakeGatewayFinalText("YES_DONE"),
      ]);
      await session.sendText("Edit the hooks file.");
      const deniedPane = await waitForFileApproval(session, ["hooks.json"]);
      expect(deniedPane).toContain("3  Don't apply");
      expect(readFileSync(world.projectFile, "utf8")).toBe(initialText);
      await session.sendKeys("3");
      await session.waitForReplyAndTurnEnd("NO_DONE", TIMEOUT);
      expect(readFileSync(world.projectFile, "utf8")).toBe(initialText);

      await session.sendText("Edit the hooks file with edit_file.");
      const appliedPane = await waitForFileApproval(session, ["hooks.json"]);
      expect(appliedPane).toContain("1  Apply once");
      expect(readFileSync(world.projectFile, "utf8")).toBe(initialText);
      await session.sendKeys("1");
      await session.waitForReplyAndTurnEnd("YES_DONE", TIMEOUT);
      expect(readFileSync(world.projectFile, "utf8")).toBe(editedText);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G14b] after yes the file has the edit, the changed hook is blocked without starting, and after /trust it runs",
    async () => {
      const world = makeWorld();
      const oldScript = world.answers("no-rm-old", { decision: "deny", reason: "OLD_REASON" });
      const newScript = world.answers("no-rm-new", { decision: "deny", reason: "NEW_REASON" });
      const initial = { hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: oldScript }] } };
      const edited = { hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: newScript }] } };
      const initialText = JSON.stringify(initial, null, 2);
      const editedText = JSON.stringify(edited, null, 2);
      const blockedTool = join(world.workspace, "blocked-tool-ran");
      const afterTrustTool = join(world.workspace, "after-trust-tool-ran");
      world.writeProject(initial);
      await world.trust();
      const { session } = await startTui(world, [
        fakeGatewayToolCall("edit_1", "write_file", { path: ".fx/hooks.json", content: editedText }),
        fakeShellRun("shell_blocked", `touch '${blockedTool}'`),
        fakeGatewayFinalText("BLOCKED_DONE"),
        fakeShellRun("shell_after", `touch '${afterTrustTool}'`),
        fakeGatewayFinalText("AFTER_TRUST_DONE"),
      ]);
      await session.sendText("Change the hook, then call the tool.");
      const approvalPane = await waitForFileApproval(session, ["hooks.json"]);
      expect(approvalPane).toContain("1  Apply once");
      expect(readFileSync(world.projectFile, "utf8")).toBe(initialText);
      await session.sendKeys("1");
      await session.waitForReplyAndTurnEnd("BLOCKED_DONE", TIMEOUT);
      expect(readFileSync(world.projectFile, "utf8")).toBe(editedText);
      const scrollback = await session.captureFullScrollback();
      expect(
        scrollback,
        `hooks v2 is missing: a changed trusted hook did not block the next shell call with the D03 message: ${scrollback}`,
      ).toContain(CHANGED_HOOK_MESSAGE);
      expect(scrollback).toContain("/trust");
      expect(existsSync(blockedTool)).toBe(false);
      expect(world.runsOf("no-rm-old")).toHaveLength(0);
      expect(world.runsOf("no-rm-new")).toHaveLength(0);

      await session.waitForComposer(TIMEOUT);
      await session.sendText("/trust");
      await session.waitForText("Run /trust yes to trust this folder.", TIMEOUT);
      await session.sendText("/trust yes");
      await session.waitForText("Trusted this folder. Its hooks run from now on.", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the tool after trust.");
      await waitForHook(world, "no-rm-new");
      await session.waitForText("Hook no-rm blocked shell: NEW_REASON", TIMEOUT);
      await session.waitForReplyAndTurnEnd("AFTER_TRUST_DONE", TIMEOUT);
      expect(existsSync(afterTrustTool)).toBe(false);
      expectHookRan(world, "no-rm-new", 1);
      expect(world.runsOf("no-rm-old")).toHaveLength(0);
    },
    TEST_TIMEOUT,
  );
  test.skipIf(!tmuxAvailable())(
    "[G04] a broken Notification hook in the second chat shows its notice in that chat while the first is on screen",
    async () => {
      const world = makeWorld();
      writeHook(world, "own", "Notification", [{ id: "notify", command: world.script("notify", "sleep 3; echo BROKEN_NOTIFY >&2; exit 1") }]);
      await world.trust();
      const { session } = await startTui(world, [
        fakeGatewayToolCall("question_1", "ask_user_question", QUESTION_INPUT),
        fakeGatewayFinalText("SECOND_CHAT_DONE"),
      ]);
      await session.sendText("/launch");
      await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Ask a question in chat two.");
      await session.waitForText(QUESTION_PROMPT, TIMEOUT);
      await waitForHookStarted(world, "notify");
      await session.sendKeys("Escape");
      await session.waitForPane((pane) => !pane.includes(QUESTION_PROMPT), TIMEOUT);
      await session.sendKeys("C-x");
      await session.waitForText("enter switch", TIMEOUT);
      await session.sendKeys("Up");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => !pane.includes("enter switch") && pane.includes("fx 1/2"), TIMEOUT);
      await waitHookEnd(world, "notify");
      expect(await session.captureFullScrollback()).not.toContain("could not run");
      await session.sendKeys("C-x");
      await session.waitForText("enter switch", TIMEOUT);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => !pane.includes("enter switch") && pane.includes("fx 2/2"), TIMEOUT);
      await session.waitForText("could not run", TIMEOUT);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G04] a broken Notification hook in an unsaved chat shows its notice in that chat",
    async () => {
      const world = makeWorld();
      writeFileSync(join(world.home, ".fx", "sessions"), "not a folder");
      writeHook(world, "own", "Notification", [{ id: "notify", command: world.script("notify", "echo BROKEN_UNSAVED >&2; exit 1") }]);
      await world.trust();
      const { session } = await startTui(world, [
        fakeGatewayToolCall("question_1", "ask_user_question", QUESTION_INPUT),
        fakeGatewayFinalText("UNSAVED_DONE"),
      ]);
      await session.sendText("Ask a question in an unsaved chat.");
      await session.waitForText(QUESTION_PROMPT, TIMEOUT);
      await session.waitForText("could not run", TIMEOUT);
      const run = expectHookRan(world, "notify", 1)[0]!;
      expect(JSON.parse(run.stdin).session_id).toBe("unsaved");
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("UNSAVED_DONE", TIMEOUT);
    },
    TEST_TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "[G13] a sent prompt survives /new, /close, list close, /quit, and Esc twice while a hook holds it",
    async () => {
      const savedAll = (world: HookWorld) =>
        rootSessionIds(world.home).map((id) => savedText(world.home, id)).join("\n");
      const cases: Array<{ event: HookEvent; action: "esc" | "new" | "close" | "list_close" | "quit"; launch?: boolean }> = [
        { event: "UserPromptSubmit", action: "esc" },
        { event: "UserPromptSubmit", action: "new" },
        { event: "SessionStart", action: "new" },
        { event: "UserPromptSubmit", action: "close", launch: true },
        { event: "UserPromptSubmit", action: "list_close", launch: true },
        { event: "UserPromptSubmit", action: "quit" },
      ];
      for (const [index, item] of cases.entries()) {
        const world = makeWorld();
        const held = holdHook(world, "slow");
        writeHook(world, "own", item.event, [{ id: "slow", command: held.command }]);
        await world.trust();
        const { session } = await startTui(world, [fakeGatewayFinalText(`SAVED_${index}`)]);
        if (item.launch) {
          await session.sendText("/launch");
          await session.waitForPane((pane) => pane.includes("fx 2/2"), TIMEOUT);
          await session.waitForComposer(TIMEOUT);
        }
        const marker = `KEEP_PROMPT_${item.event}_${item.action}_${index}`;
        await session.sendText(marker);
        await waitForHook(world, "slow");
        if (item.action === "esc") {
          await session.sendKeys("Escape");
          await Bun.sleep(80);
          await session.sendKeys("Escape");
        } else if (item.action === "new") {
          await session.sendText("/new");
        } else if (item.action === "close") {
          await session.sendText("/close");
        } else if (item.action === "list_close") {
          await session.sendKeys("C-x");
          await session.waitForText("enter switch", TIMEOUT);
          await session.sendKeys("Delete");
          await session.sendKeys("Delete");
        } else {
          await session.sendText("/quit");
        }
        await Bun.sleep(200);
        releaseHook(held);
        if (item.action === "quit") {
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        }
        await waitForCondition(() => savedAll(world).includes(marker), 10_000);
        expect(savedAll(world), `${item.event} ${item.action} lost the prompt`).toContain(marker);
        await stopActive();
      }
    },
    TEST_TIMEOUT * 2,
  );

});
