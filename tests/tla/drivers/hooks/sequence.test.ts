// Runs the real fx for S01 to S18 of sequences.md in this folder, reads
// its hook_step trace, and checks the steps against the trace's own outside
// evidence: hook script times and stdin, model request times, and the tool's file.
import { afterEach, describe, expect, test } from "bun:test";
import type { ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fxChildEnv } from "../../../evals/eval-helpers";
import { waitForCondition } from "../../../e2e/fixtures/shared-helpers";
import { spawnFx } from "../../../e2e/fx-spawn";
import { HookWorld, HOOK_TIMEOUT } from "../../../e2e/hook-harness";
import { makeFifo } from "../../../e2e/fixtures/wait-helpers";
import { LineQueue } from "../../../e2e/line-queue";
import { processAlive, signalableProcessId, signalProcess } from "../../../e2e/process-alive";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  startFakeGateway,
  TmuxSession,
  type FakeGatewayResponse,
} from "../../../e2e/tmux-helpers";
import { agentLines, brokenRules, leakedText, parseSteps, readSteps, sequenceDiff, type Step } from "./steps";

// Trace times come from fx, script times from perl Time::HiRes, and gateway
// times from Date.now() when a completion request lands. All are wall
// milliseconds on the same machine; they differ only by process spawn, pipe
// reads, and scheduling, a few ms normally. 500 ms covers a loaded CI machine
// without hiding a real order swap, and is far below the sleeps in S14 and S15.
const TIME_SLACK_MS = 500;

const worlds: HookWorld[] = [];

function newWorld(settings?: Record<string, unknown>): HookWorld {
  const world = new HookWorld(settings);
  writeFileSync(world.trace, "");
  worlds.push(world);
  return world;
}

// Hook scripts record their shell pid in `<run>.start` and a long-running child in
// `<run>.child`. Kill any that outlived their test, each by its own pid.
function stopLeftoverHookProcesses(world: HookWorld): number[] {
  const records = join(world.top, "records");
  if (!existsSync(records)) return [];
  const stopped: number[] = [];
  for (const name of readdirSync(records)) {
    if (!name.endsWith(".start")) continue;
    const base = join(records, name.slice(0, -".start".length));
    const pids: number[] = [];
    const match = /\.(\d+)\.start$/.exec(name);
    if (match) pids.push(Number(match[1]));
    const childFile = `${base}.child`;
    if (existsSync(childFile)) {
      const child = Number(readFileSync(childFile, "utf8").trim());
      if (Number.isSafeInteger(child)) pids.push(child);
    }
    for (const pid of pids) {
      if (!signalableProcessId(pid) || !processAlive(pid)) continue;
      try {
        signalProcess(pid, "SIGKILL");
        stopped.push(pid);
      } catch {}
    }
  }
  return stopped;
}

afterEach(async () => {
  const stopped: number[] = [];
  for (const world of worlds.splice(0)) {
    stopped.push(...stopLeftoverHookProcesses(world));
    world.cleanup();
  }
  if (stopped.length > 0) {
    await waitForCondition(() => stopped.every((pid) => !processAlive(pid)), 2_000);
  }
});

const sha8 = (text: string) =>
  createHash("sha256").update(text).digest("hex").slice(0, 8);

function traceSoFar(path: string): Step[] {
  return existsSync(path) ? parseSteps(readFileSync(path, "utf8")) : [];
}

// Named cut for scenarios whose oracle sequence starts after the hook-file load:
// the leading load lines happen before the first designed step and are checked
// by S11 and S17 themselves.
function withoutHookLoads(steps: Step[], scenario: string): Step[] {
  const at = steps.findIndex((step) => step.step !== "load");
  if (at < 0) throw new Error(`${scenario}: the trace has only load steps`);
  return steps.slice(at);
}

// Named cut for S14: the model and the question tool's own steps happen before
// Notification fires, and S14 checks the Notification run from its fire on.
function fromNotificationFire(steps: Step[], scenario: string): Step[] {
  const at = steps.findIndex((step) => step.step === "fire" && step.on === "Notification");
  if (at < 0) throw new Error(`${scenario}: the trace has no Notification fire`);
  return steps.slice(at);
}

// Chooses the main agent's lines: the session id that fx returned for the run,
// or the only agent in the trace when fx gave no id (S17 stops before a session).
function mainAgentSteps(steps: Step[], sessionId: string | undefined, scenario: string): Step[] {
  const agents = [...new Set(steps.map((step) => String(step.agent)))];
  const agent = sessionId !== undefined ? (agents.includes(sessionId) ? sessionId : undefined) : agents.length === 1 ? agents[0] : undefined;
  if (!agent) throw new Error(`${scenario}: cannot choose the main agent (session_id=${sessionId ?? "none"}, trace agents=${agents.join(", ") || "none"})`);
  return agentLines(steps, agent);
}

function sessionFromHookStdin(world: HookWorld, hookId: string, scenario: string): string {
  const input = world.runsOf(hookId)[0]?.stdin ?? "";
  let id: unknown;
  try { id = JSON.parse(input).session_id; } catch { id = undefined; }
  if (typeof id !== "string" || !id) throw new Error(`${scenario}: hook ${hookId} stdin gave no session_id for the main agent`);
  return id;
}

type ToolCheck = { path: string; ran: boolean; call?: string };

/// Checks that the trace does not lie: the hook scripts' starts, ends, and stdin,
/// the fake model's request times, and each tool's file match the trace.
function checkTruth(
  steps: Step[],
  world: HookWorld,
  options: {
    hooks: string[];
    times: number[];
    tools?: ToolCheck[];
    questionBeforeExit?: boolean;
  },
): void {
  for (const id of options.hooks) {
    const starts = steps.filter((step) => step.step === "start" && step.hook === id);
    const exits = steps.filter((step) => step.step === "exit" && step.hook === id);
    const runs = world.runsOf(id);
    expect(
      starts.length,
      `trace has ${starts.length} starts of ${id}, but its script ran ${runs.length} times`,
    ).toBe(runs.length);
    expect(
      exits.length,
      `trace has ${exits.length} exits of ${id}, but its script ran ${runs.length} times`,
    ).toBe(runs.length);

    // Match each start to its recorded run by the stdin hash, so concurrent or
    // same-millisecond script starts cannot pair with the wrong trace line.
    const used = new Set<number>();
    for (const start of starts) {
      const index = runs.findIndex(
        (run, i) => !used.has(i) && sha8(run.stdin) === String(start.input),
      );
      expect(
        index,
        `trace says run ${start.run} of ${id} got input ${start.input}, but no recorded stdin has that SHA-256`,
      ).toBeGreaterThanOrEqual(0);
      used.add(index);
      const run = runs[index]!;
      const exit = exits.find(
        (step) => String(step.run) === String(start.run) && step.hook === id,
      );
      expect(exit, `run ${start.run} of ${id} has no exit step`).toBeDefined();

      const payload = JSON.parse(run.stdin) as {
        hook_event_name?: string;
        tool_use_id?: string;
      };
      const fire = steps.find(
        (step) => step.step === "fire" && String(step.run) === String(start.run),
      );
      expect(fire, `run ${start.run} has no fire step`).toBeDefined();
      expect(
        payload.hook_event_name,
        `stdin of ${id} run ${start.run} disagrees with its fire step`,
      ).toBe(String(fire!.on));
      if (fire!.call !== undefined) {
        expect(
          payload.tool_use_id,
          `stdin of ${id} run ${start.run} has the wrong tool_use_id`,
        ).toBe(String(fire!.call));
      }

      expect(
        start.at,
        `trace start of ${id} at ${start.at} is not near the script start ${run.start}`,
      ).toBeGreaterThanOrEqual(run.start - TIME_SLACK_MS);
      expect(
        start.at,
        `trace start of ${id} at ${start.at} is not near the script start ${run.start}`,
      ).toBeLessThanOrEqual(run.start + TIME_SLACK_MS);
      expect(exit!.at, `trace exit of ${id} precedes its start`).toBeGreaterThanOrEqual(
        start.at,
      );

      if (run.end !== null) {
        expect(run.end, `script ${id} ended before it started`).toBeGreaterThanOrEqual(
          run.start,
        );
        expect(
          exit!.at,
          `trace exit of ${id} at ${exit!.at} is not near the script end ${run.end}`,
        ).toBeGreaterThanOrEqual(run.end - TIME_SLACK_MS);
        expect(
          exit!.at,
          `trace exit of ${id} at ${exit!.at} is not near the script end ${run.end}`,
        ).toBeLessThanOrEqual(run.end + TIME_SLACK_MS);
      } else {
        const how = String(exit!.how);
        expect(
          how === "stopped" || how === "timeout" || how.startsWith("signal:"),
          `trace exit of ${id} is ${how}, but the script wrote no end time`,
        ).toBe(true);
      }
    }
  }

  for (const start of steps.filter((step) => step.step === "start")) {
    expect(
      options.hooks.includes(String(start.hook)),
      `trace starts hook ${start.hook}, which this test did not configure`,
    ).toBe(true);
  }

  const requests = steps.filter((step) => step.step === "model_request");
  expect(
    requests.length,
    `trace has ${requests.length} model_request steps, the fake model got ${options.times.length}`,
  ).toBe(options.times.length);
  requests.forEach((step, index) => {
    const at = options.times[index]!;
    expect(
      step.at,
      `model_request ${index + 1} at ${step.at} is not near the gateway time ${at}`,
    ).toBeGreaterThanOrEqual(at - TIME_SLACK_MS);
    expect(
      step.at,
      `model_request ${index + 1} at ${step.at} is not near the gateway time ${at}`,
    ).toBeLessThanOrEqual(at + TIME_SLACK_MS);
  });

  for (const tool of options.tools ?? []) {
    const starts = steps.filter(
      (step) =>
        step.step === "tool_start" &&
        (tool.call === undefined || String(step.call) === tool.call),
    );
    const ends = steps.filter(
      (step) =>
        step.step === "tool_end" &&
        (tool.call === undefined || String(step.call) === tool.call),
    );
    if (!tool.ran) {
      expect(
        starts.length,
        `trace starts tool call ${tool.call ?? "(any)"}, but the tool must not run`,
      ).toBe(0);
      expect(
        ends.length,
        `trace ends tool call ${tool.call ?? "(any)"}, but the tool must not run`,
      ).toBe(0);
      expect(existsSync(tool.path), `${tool.path} exists although the tool did not run`).toBe(
        false,
      );
      continue;
    }
    expect(
      starts.length,
      `trace has ${starts.length} tool_start steps for ${tool.call ?? "(any)"}, not 1`,
    ).toBe(1);
    expect(
      ends.length,
      `trace has ${ends.length} tool_end steps for ${tool.call ?? "(any)"}, not 1`,
    ).toBe(1);
    expect(existsSync(tool.path), `${tool.path} is missing after the tool ran`).toBe(true);
    const mtime = statSync(tool.path).mtimeMs;
    expect(
      mtime,
      `${tool.path} was written at ${mtime}, before tool_start at ${starts[0]!.at}`,
    ).toBeGreaterThanOrEqual(starts[0]!.at - TIME_SLACK_MS);
    expect(
      mtime,
      `${tool.path} was written at ${mtime}, after tool_end at ${ends[0]!.at}`,
    ).toBeLessThanOrEqual(ends[0]!.at + TIME_SLACK_MS);
  }

  if (options.questionBeforeExit) {
    const question = steps.find((step) => step.step === "question");
    expect(question, "trace has no question step").toBeDefined();
    for (const id of options.hooks) {
      for (const run of world.runsOf(id)) {
        expect(run.end, `hook ${id} wrote no end time`).not.toBeNull();
        expect(
          question!.at,
          `question appears at ${question!.at}, only after hook ${id} ended at ${run.end}`,
        ).toBeLessThan(run.end!);
      }
    }
  }
}

class MiniAcp {
  private readonly queue = new LineQueue();
  private buffer = "";
  private readonly decoder = new TextDecoder();

  constructor(private readonly proc: ChildProcess) {
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += this.decoder.decode(chunk, { stream: true });
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) if (line.trim()) this.queue.push(line);
    });
  }

  static start(world: HookWorld, gateway: ReturnType<typeof startFakeGateway>): MiniAcp {
    const base = fxChildEnv({}, { keepCredentials: true });
    const env = {
      ...base,
      ...world.gatewayEnv(gateway),
      NO_COLOR: "1",
      FX_DISABLE_KEYCHAIN: "1",
    };
    const proc = spawnFx(["acp"], {
      cwd: world.workspace,
      env,
      stdio: ["pipe", "pipe", "pipe"],
    });
    return new MiniAcp(proc);
  }

  send(message: object): void {
    this.proc.stdin!.write(`${JSON.stringify(message)}\n`);
  }

  async waitFor(predicate: (message: any) => boolean, timeoutMs = 30_000): Promise<any> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const remaining = deadline - Date.now();
      if (remaining <= 0) throw new Error("ACP wait timed out");
      const line = await this.queue.next(
        remaining,
        () => new Error("ACP read timed out"),
      );
      const message = JSON.parse(line);
      if (predicate(message)) return message;
    }
  }

  async request(method: string, params: object, id: number): Promise<any> {
    this.send({ jsonrpc: "2.0", id, method, params });
    return await this.waitFor((message) => message.id === id);
  }

  async close(): Promise<void> {
    if (this.proc.exitCode !== null || this.proc.signalCode !== null) return;
    const exited = new Promise<void>((resolve) =>
      this.proc.once("exit", () => resolve()),
    );
    this.proc.stdin!.end();
    this.proc.kill("SIGTERM");
    const kill = setTimeout(() => this.proc.kill("SIGKILL"), 200);
    await exited;
    clearTimeout(kill);
  }
}

describe("[dev-experiment:hooks] the hook steps of sequences S01 to S18", () => {
  test("[S01] a hook denies a tool: the trace blocks with no permission or tool", async () => {
    const world = newWorld();
    const marker = "TRACE_LEAK_MARKER_S01";
    const reason = `no rm here ${marker}`;
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "no-rm",
            tool: "shell",
            command: world.answers("no-rm", { decision: "deny", reason }),
          },
        ],
      },
    });
    await world.trust();
    const prompt = `Make the file ${marker}.`;
    const command = `: ${marker}; touch '${world.toolRan}'`;
    const turn = await world.ask(prompt, [
      fakeShellRun("call_1", command),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    const traceSteps = withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S01"), "S01");
    expect(
      sequenceDiff(traceSteps, [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match no-rm",
        "trust no-rm trusted",
        "start no-rm",
        "exit no-rm exit:0",
        "answer no-rm deny",
        "result deny",
        "act block",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["no-rm"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: false }],
    });
    expect(steps.some((step) => ["permission", "tool_start", "tool_end"].includes(step.step))).toBe(
      false,
    );
    expect(turn.bodies[1]).toContain(reason);
    expect(
      leakedText(readFileSync(world.trace, "utf8"), [marker, "no rm here", prompt, command]),
      "the trace leaked prompt, command, or answer text",
    ).toEqual([]);
  }, HOOK_TIMEOUT);

  test("[S02] a hook has no opinion: fx asks, then runs the tool and fires PostToolUse", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "look", tool: "shell", command: world.script("look") }],
        PostToolUse: [{ id: "post", tool: "shell", command: world.script("post") }],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    const traceSteps = withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S02"), "S02");
    expect(
      sequenceDiff(traceSteps, [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match look",
        "trust look trusted",
        "start look",
        "exit look exit:0",
        "answer look none",
        "result none",
        "act ask",
        "permission allowed mode call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "fire PostToolUse call=call_1",
        "match post",
        "trust post trusted",
        "start post",
        "exit post exit:0",
        "answer post none",
        "result none",
        "act none",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["look", "post"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: true }],
    });
  }, HOOK_TIMEOUT);

  test("[S03] a hook allows: the permission is allowed by the hook", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "ok",
            tool: "shell",
            command: world.answers("ok", { decision: "allow" }),
          },
        ],
        PostToolUse: [{ id: "post", tool: "shell", command: world.script("post") }],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    const traceSteps = withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S03"), "S03");
    expect(
      sequenceDiff(traceSteps, [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match ok",
        "trust ok trusted",
        "start ok",
        "exit ok exit:0",
        "answer ok allow",
        "result allow",
        "act allow",
        "permission allowed hook call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "fire PostToolUse call=call_1",
        "match post",
        "trust post trusted",
        "start post",
        "exit post exit:0",
        "answer post none",
        "result none",
        "act none",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["ok", "post"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: true }],
    });
  }, HOOK_TIMEOUT);

  test("[S04] a hook allows, and a deny rule matches: permission is denied by the rule", async () => {
    const world = newWorld({ experimental: { hooks: true }, permission_mode: "auto", permission: { bash: "deny" }, sandbox: "none" });
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "ok",
            tool: "shell",
            command: world.answers("ok", { decision: "allow" }),
          },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ], { flags: [] }); // Full access ignores the rules, so this row needs another mode.
    const steps = readSteps(world.trace);
    const traceSteps = withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S04"), "S04");
    expect(
      sequenceDiff(traceSteps, [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match ok",
        "trust ok trusted",
        "start ok",
        "exit ok exit:0",
        "answer ok allow",
        "result allow",
        "act allow",
        "permission denied rule call=call_1",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["ok"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: false }],
    });
    expect(steps.some((step) => step.step === "tool_start")).toBe(false);
  }, HOOK_TIMEOUT);

  test("[S05] a hook breaks: it blocks by default, and asks without blocking when if_broken is continue", async () => {
    const blocking = newWorld();
    blocking.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "bad",
            tool: "shell",
            command: blocking.script("bad", "echo hello"),
          },
        ],
      },
    });
    await blocking.trust();
    const blockedTurn = await blocking.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${blocking.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const blockedSteps = readSteps(blocking.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(blockedSteps, blockedTurn.json?.session_id, "S05"), "S05"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match bad",
        "trust bad trusted",
        "start bad",
        "exit bad exit:0",
        "answer bad broken",
        "result deny",
        "act block",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(blockedSteps), "broken rules").toEqual([]);
    checkTruth(blockedSteps, blocking, {
      hooks: ["bad"],
      times: blockedTurn.times,
      tools: [{ call: "call_1", path: blocking.toolRan, ran: false }],
    });

    const passing = newWorld();
    passing.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "bad",
            tool: "shell",
            command: passing.script("bad", "echo hello"),
            if_broken: "continue",
          },
        ],
      },
    });
    await passing.trust();
    const passedTurn = await passing.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${passing.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const passedSteps = readSteps(passing.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(passedSteps, passedTurn.json?.session_id, "S05 continue"), "S05 continue"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match bad",
        "trust bad trusted",
        "start bad",
        "exit bad exit:0",
        "answer bad broken",
        "result none",
        "act ask",
        "permission allowed mode call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(passedSteps, { nonBlocking: ["bad"] }), "broken rules").toEqual([]);
    checkTruth(passedSteps, passing, {
      hooks: ["bad"],
      times: passedTurn.times,
      tools: [{ call: "call_1", path: passing.toolRan, ran: true }],
    });
  }, HOOK_TIMEOUT);

  test("[S06] a changed hook: trust is changed and it blocks without a start", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "guard",
            tool: "shell",
            command: world.answers("guard", { decision: "deny", reason: "no" }),
          },
        ],
      },
    });
    await world.trust();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "guard",
            tool: "shell",
            command: world.answers("guard-v2", { decision: "deny", reason: "no" }),
          },
        ],
      },
    });
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S06"), "S06"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match guard",
        "trust guard changed",
        "answer guard changed",
        "result deny",
        "act block",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["guard"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: false }],
    });
    expect(steps.some((step) => step.step === "start")).toBe(false);
    expect(world.runsOf("guard").length).toBe(0);
    expect(world.runsOf("guard-v2").length).toBe(0);
  }, HOOK_TIMEOUT);

  test("[S07] a new hook: trust is new and it neither starts nor answers", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "new-hook", tool: "shell", command: world.script("new-hook") }],
      },
    });
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S07"), "S07"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match new-hook",
        "trust new-hook new",
        "act ask",
        "permission allowed mode call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    expect(steps.some((step) => step.step === "result")).toBe(false);
    expect(
      steps.filter((step) => step.hook === "new-hook" && ["start", "answer"].includes(step.step)),
    ).toEqual([]);
    checkTruth(steps, world, {
      hooks: ["new-hook"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: true }],
    });
  }, HOOK_TIMEOUT);

  test("[S08] no hook fits: fire, match none, then act ask with no result", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "other", tool: "read_file", command: world.script("other") }],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S08"), "S08"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match -",
        "act ask",
        "permission allowed mode call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    expect(steps.some((step) => step.step === "result")).toBe(false);
    checkTruth(steps, world, {
      hooks: ["other"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: true }],
    });
  }, HOOK_TIMEOUT);

  test("[S09] two hooks, one denies: both start before the result, which follows both answers", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "allow",
            tool: "shell",
            command: world.answers("allow", { decision: "allow" }),
          },
          {
            id: "deny",
            tool: "shell",
            command: world.answers("deny", { decision: "deny", reason: "no" }),
          },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S09"), "S09"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match allow,deny",
        ["trust allow trusted", "start allow", "trust deny trusted", "start deny"],
        ["exit allow exit:0", "answer allow allow", "exit deny exit:0", "answer deny deny"],
        "result deny",
        "act block",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["allow", "deny"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: false }],
    });
    expect(world.runsOf("allow")[0]!.stdin).toBe(world.runsOf("deny")[0]!.stdin);
  }, HOOK_TIMEOUT);

  test("[S10] after a tool: result context leads to act add before the next model request", async () => {
    const world = newWorld();
    const context = "POST-CONTEXT-S10";
    world.writeOwn({
      hooks: {
        PostToolUse: [
          {
            id: "post",
            tool: "shell",
            command: world.answers("post", { additional_context: context }),
          },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S10"), "S10"), [
        "model_request n=1",
        "permission allowed mode call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "fire PostToolUse call=call_1",
        "match post",
        "trust post trusted",
        "start post",
        "exit post exit:0",
        "answer post context",
        "result context",
        "act add",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["post"],
      times: turn.times,
      tools: [{ call: "call_1", path: world.toolRan, ran: true }],
    });
    const actAdd = steps.find((step) => step.step === "act" && step.do === "add")!;
    const requests = steps.filter((step) => step.step === "model_request");
    expect(requests[1]!.at).toBeGreaterThanOrEqual(actAdd.at);
    const post = world.runsOf("post")[0]!;
    expect(turn.times[1]).toBeGreaterThanOrEqual(post.end! - TIME_SLACK_MS);
    expect(turn.bodies[1]).toContain(context);
  }, HOOK_TIMEOUT);

  test("[S11] a new session with a prompt: loads, SessionStart add, UserPromptSubmit send, then the model", async () => {
    const world = newWorld();
    const context = "START-CONTEXT-S11";
    world.writeOwn({
      hooks: {
        SessionStart: [
          {
            id: "start-ctx",
            command: world.answers("start-ctx", { additional_context: context }),
          },
        ],
        UserPromptSubmit: [{ id: "prompt", command: world.script("prompt") }],
      },
    });
    await world.trust();
    const turn = await world.ask("Hello.", [fakeGatewayFinalText("hi")]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(mainAgentSteps(steps, turn.json?.session_id, "S11"), [
        "load own ok",
        "load project missing",
        "fire SessionStart",
        "match start-ctx",
        "trust start-ctx trusted",
        "start start-ctx",
        "exit start-ctx exit:0",
        "answer start-ctx context",
        "result context",
        "act add",
        "fire UserPromptSubmit",
        "match prompt",
        "trust prompt trusted",
        "start prompt",
        "exit prompt exit:0",
        "answer prompt none",
        "result none",
        "act send",
        "model_request n=1",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, { hooks: ["start-ctx", "prompt"], times: turn.times });
    expect(turn.bodies[0]).toContain(context);
  }, HOOK_TIMEOUT);

  test("[S12] a prompt is denied: result deny and act block, with no model request", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        UserPromptSubmit: [
          {
            id: "no-prompt",
            command: world.answers("no-prompt", { decision: "deny", reason: "not now" }),
          },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Hello.", [fakeGatewayFinalText("never")]);
    const steps = readSteps(world.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, sessionFromHookStdin(world, "no-prompt", "S12"), "S12"), "S12"), [
        "fire UserPromptSubmit",
        "match no-prompt",
        "trust no-prompt trusted",
        "start no-prompt",
        "exit no-prompt exit:0",
        "answer no-prompt deny",
        "result deny",
        "act block",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: ["no-prompt"],
      times: turn.times,
      tools: [{ path: world.toolRan, ran: false }],
    });
    expect(steps.some((step) => step.step === "model_request")).toBe(false);
    expect(turn.bodies).toHaveLength(0);
  }, HOOK_TIMEOUT);

  test("[S13] Stop continues three times, and the fourth Stop ends without a start", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        Stop: [
          {
            id: "tests",
            command: world.answers("tests", { decision: "continue", reason: "go on" }),
          },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Keep going.", [
      fakeGatewayFinalText("one"),
      fakeGatewayFinalText("two"),
      fakeGatewayFinalText("three"),
      fakeGatewayFinalText("four"),
    ]);
    const steps = readSteps(world.trace);
    const stopContinue = (n: number) => [
      "fire Stop",
      "match tests",
      "trust tests trusted",
      "start tests",
      "exit tests exit:0",
      "answer tests continue",
      "result continue",
      "act continue",
      `model_request n=${n}`,
    ];
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S13"), "S13"), [
        "model_request n=1",
        ...stopContinue(2),
        ...stopContinue(3),
        ...stopContinue(4),
        "fire Stop",
        "act end",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, { hooks: ["tests"], times: turn.times });
    expect(world.runsOf("tests")).toHaveLength(3);
    expect(turn.times).toHaveLength(4);
  }, HOOK_TIMEOUT);

  test("[S14] a question to the person: Notification fires and matches before the question, which does not wait for the hook", async () => {
    const world = newWorld();
    const question = "WHICH_COLOR_FOR_S14";
    const gate = join(world.top, "s14-question-gate.fifo");
    makeFifo(gate);
    world.writeOwn({
      hooks: {
        Notification: [
          {
            id: "ask-hook",
            command: world.script("ask-hook", `IFS= read -r _ < '${gate}'`),
          },
        ],
      },
    });
    await world.trust();
    const times: number[] = [];
    const answer: FakeGatewayResponse = fakeGatewayToolCall("call_q", "ask_user_question", {
      questions: [{ question, options: [{ label: "Red" }, { label: "Blue" }] }],
    });
    const gateway = startFakeGateway([
      () => {
        times.push(Date.now());
        return answer;
      },
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await TmuxSession.create({
        cwd: world.workspace,
        env: { ...world.gatewayEnv(gateway), FX_PERMISSION_MODE: "yolo" },
        stderrPath: join(world.top, "stderr.log"),
        isolated: true,
        width: 100,
        height: 32,
      });
      await session.waitForComposer(HOOK_TIMEOUT);
      await session.sendText("Ask me a question.");
      await session.waitForText(question, HOOK_TIMEOUT);
      const questionSeenAt = Date.now();
      if (traceSoFar(world.trace).length > 0) {
        await waitForCondition(() => world.runsOf("ask-hook").length === 1, 15_000);
        expect(world.runsOf("ask-hook")[0]!.end, "the hook ended before the question was answered").toBeNull();
        writeFileSync(gate, "go\n");
        await waitForCondition(() => {
          const runs = world.runsOf("ask-hook");
          return (
            runs.length === 1 &&
            runs[0]!.end !== null &&
            traceSoFar(world.trace).some(
              (step) => step.step === "exit" && step.hook === "ask-hook",
            ) &&
            traceSoFar(world.trace).some(
              (step) => step.step === "answer" && step.hook === "ask-hook",
            )
          );
        }, 15_000);
      }
      const steps = readSteps(world.trace);
      const traceSteps = fromNotificationFire(
        mainAgentSteps(steps, sessionFromHookStdin(world, "ask-hook", "S14"), "S14"),
        "S14",
      );
      const questions = traceSteps.filter((step) => step.step === "question");
      expect(questions, "exactly one question").toHaveLength(1);
      expect(traceSteps.indexOf(questions[0]!), "question after fire and match").toBeGreaterThan(1);
      expect(
        sequenceDiff(traceSteps.filter((step) => step.step !== "question"), [
          "fire Notification",
          "match ask-hook",
          "trust ask-hook trusted",
          "start ask-hook",
          "exit ask-hook exit:0",
          "answer ask-hook none",
        ]),
      ).toBeNull();
      expect(brokenRules(steps, { cutTrace: true }), "broken rules").toEqual([]);
      checkTruth(steps, world, {
        hooks: ["ask-hook"],
        times,
        questionBeforeExit: true,
      });
      expect(steps.some((step) => step.step === "result" || step.step === "act")).toBe(false);
      const run = world.runsOf("ask-hook")[0]!;
      expect(questionSeenAt).toBeLessThan(run.end!);
    } finally {
      try {
        await session?.kill();
      } finally {
        gateway.stop();
      }
    }
  }, 120_000);

  test("[S15] a cancel while two hooks run: both exit stopped, then result cancelled and act none", async () => {
    const world = newWorld();
    const marker = join(world.workspace, "cancel-marker");
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "slow-a", tool: "shell", command: world.script("slow-a", "exec sleep 30") },
          { id: "slow-b", tool: "shell", command: world.script("slow-b", "exec sleep 30") },
        ],
      },
    });
    await world.trust();
    const times: number[] = [];
    const call = fakeShellRun("call_cancel", `touch '${marker}'`);
    const gateway = startFakeGateway([
      () => {
        times.push(Date.now());
        return call;
      },
      fakeGatewayFinalText("never reached"),
    ]);
    let acp: MiniAcp | undefined;
    try {
      acp = MiniAcp.start(world, gateway);
      const initialized = await acp.request(
        "initialize",
        { protocolVersion: 1, clientCapabilities: { session: { notices: {} } } },
        1,
      );
      expect(initialized.error).toBeUndefined();
      const created = await acp.request(
        "session/new",
        { cwd: world.workspace, mcpServers: [] },
        2,
      );
      expect(created.error).toBeUndefined();
      const sessionId = created.result.sessionId as string;
      const mode = await acp.request(
        "session/set_mode",
        { sessionId, modeId: "full-access" },
        3,
      );
      expect(mode.error).toBeUndefined();

      const promptId = 40;
      acp.send({
        jsonrpc: "2.0",
        id: promptId,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Touch the marker." }] },
      });
      let response: any = undefined;
      const promptDone = acp
        .waitFor((message) => message.id === promptId, 30_000)
        .then((message) => {
          response = message;
          return message;
        });
      const bothStarted = waitForCondition(() => {
        const a = world.runsOf("slow-a");
        const b = world.runsOf("slow-b");
        if (a.length !== 1 || b.length !== 1) return false;
        try {
          JSON.parse(a[0]!.stdin);
          JSON.parse(b[0]!.stdin);
          return true;
        } catch {
          return false;
        }
      }, 5_000);
      const startedFirst = await Promise.race([bothStarted, promptDone.then(() => false)]);
      if (startedFirst) {
        acp.send({
          jsonrpc: "2.0",
          id: 41,
          method: "session/cancel",
          params: { sessionId },
        });
        await promptDone;
        await waitForCondition(
          () =>
            traceSoFar(world.trace).some(
              (step) => step.step === "result" && step.value === "cancelled",
            ),
          5_000,
        );
        for (const id of ["slow-a", "slow-b"]) {
          const pid = world.runsOf(id)[0]?.pid;
          if (pid !== undefined) {
            await waitForCondition(() => !processAlive(pid), 5_000);
          }
        }
      } else {
        await promptDone;
      }

      const steps = readSteps(world.trace);
      expect(response?.result?.stopReason, "ACP turn result").toBe("cancelled");
      expect(
        sequenceDiff(withoutHookLoads(mainAgentSteps(steps, sessionId, "S15"), "S15"), [
          "model_request n=1",
          "fire PreToolUse call=call_cancel",
          "match slow-a,slow-b",
          ["trust slow-a trusted", "start slow-a", "trust slow-b trusted", "start slow-b"],
          ["exit slow-a stopped", "exit slow-b stopped"],
          "result cancelled",
          "act none",
          "turn_end",
        ]),
      ).toBeNull();
      expect(brokenRules(steps), "broken rules").toEqual([]);
      checkTruth(steps, world, {
        hooks: ["slow-a", "slow-b"],
        times,
        tools: [{ call: "call_cancel", path: marker, ran: false }],
      });
      const cancelledAt = steps.findIndex(
        (step) => step.step === "result" && step.value === "cancelled",
      );
      expect(cancelledAt).toBeGreaterThanOrEqual(0);
      expect(
        steps
          .slice(cancelledAt + 1)
          .filter((step) =>
            ["start", "permission", "tool_start", "model_request"].includes(step.step),
          ),
        "steps after the cancel",
      ).toEqual([]);
    } finally {
      try {
        await acp?.close();
      } finally {
        gateway.stop();
      }
    }
  }, 120_000);

  test("[S16] hooks off: no hook_step line; hooks on: the same turn has the designed steps", async () => {
    const off = newWorld({ experimental: { hooks: false } });
    off.writeOwn({
      hooks: {
        PreToolUse: [{ id: "guard", tool: "shell", command: off.script("guard", "echo hello") }],
      },
    });
    const offTurn = await off.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${off.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    expect(offTurn.code, offTurn.stderr).toBe(0);
    expect(existsSync(off.toolRan)).toBe(true);
    expect(parseSteps(readFileSync(off.trace, "utf8")), "hook_step lines with hooks off").toEqual(
      [],
    );
    expect(off.runsOf("guard")).toHaveLength(0);

    const on = newWorld();
    on.writeOwn({
      hooks: {
        PreToolUse: [{ id: "look", tool: "shell", command: on.script("look") }],
      },
    });
    await on.trust();
    const onTurn = await on.ask("Make the file.", [
      fakeShellRun("call_1", `touch '${on.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(on.trace);
    expect(
      sequenceDiff(withoutHookLoads(mainAgentSteps(steps, onTurn.json?.session_id, "S16"), "S16"), [
        "model_request n=1",
        "fire PreToolUse call=call_1",
        "match look",
        "trust look trusted",
        "start look",
        "exit look exit:0",
        "answer look none",
        "result none",
        "act ask",
        "permission allowed mode call=call_1",
        "tool_start call=call_1",
        "tool_end call=call_1",
        "model_request n=2",
        "turn_end",
      ]),
    ).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, on, {
      hooks: ["look"],
      times: onTurn.times,
      tools: [{ call: "call_1", path: on.toolRan, ran: true }],
    });
  }, HOOK_TIMEOUT);

  test("[S17] an invalid own file: load own invalid and turn_end, with no fire or model request", async () => {
    const world = newWorld();
    world.writeOwn("{not json");
    const turn = await world.ask("Hello.", [fakeGatewayFinalText("never")]);
    const steps = readSteps(world.trace);
    expect(sequenceDiff(mainAgentSteps(steps, turn.json?.session_id, "S17"), ["load own invalid", "turn_end"])).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    checkTruth(steps, world, {
      hooks: [],
      times: turn.times,
      tools: [{ path: world.toolRan, ran: false }],
    });
    expect(steps.filter((step) => ["fire", "model_request"].includes(step.step))).toEqual([]);
    expect(turn.times).toHaveLength(0);
  }, HOOK_TIMEOUT);

  test("[S18] three tool calls in one reply: three runs in call order, each acting before its tool", async () => {
    const world = newWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "echo", tool: "shell", command: world.script("echo") }],
      },
    });
    await world.trust();
    const files = ["1", "2", "3"].map((suffix) =>
      join(world.workspace, `tool-ran-${suffix}`),
    );
    const calls = files.map((file, index) => ({
      id: `call_${index + 1}`,
      command: `touch '${file}'`,
    }));
    const reply = fakeGatewaySse([
      ...calls.map((call) => ({
        type: "tool-call",
        toolCallId: call.id,
        toolName: "shell",
        input: {
          request: {
            yield_time_ms: 30_000,
            action: "run",
            command: call.command,
          },
        },
      })),
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
    const turn = await world.ask("Make three files.", [
      reply,
      fakeGatewayFinalText("done"),
    ]);
    const steps = readSteps(world.trace);
    const wanted: (string | string[])[] = ["model_request n=1"];
    for (const call of ["call_1", "call_2", "call_3"]) {
      wanted.push(
        "fire PreToolUse call=" + call,
        "match echo",
        "trust echo trusted",
        "start echo",
        "exit echo exit:0",
        "answer echo none",
        "result none",
        "act ask",
      );
    }
    for (const call of ["call_1", "call_2", "call_3"]) {
      wanted.push(
        "permission allowed mode call=" + call,
        "tool_start call=" + call,
      );
    }
    // The shell commands of one reply run at the same time; fx takes their results in the order of the calls.
    for (const call of ["call_1", "call_2", "call_3"]) wanted.push("tool_end call=" + call);
    wanted.push("model_request n=2", "turn_end");
    expect(sequenceDiff(withoutHookLoads(mainAgentSteps(steps, turn.json?.session_id, "S18"), "S18"), wanted)).toBeNull();
    expect(brokenRules(steps), "broken rules").toEqual([]);
    const fires = steps.filter(
      (step) => step.step === "fire" && step.on === "PreToolUse",
    );
    expect(fires.map((step) => String(step.call))).toEqual(
      calls.map((call) => call.id),
    );
    for (const call of calls) {
      const fire = fires.find((step) => step.call === call.id)!;
      const actIndex = steps.findIndex(
        (step) => step.step === "act" && String(step.run) === String(fire.run),
      );
      const toolStartIndex = steps.findIndex(
        (step) => step.step === "tool_start" && step.call === call.id,
      );
      expect(actIndex, `run of ${call.id} has no act`).toBeGreaterThanOrEqual(0);
      expect(toolStartIndex, `run of ${call.id} has no tool_start`).toBeGreaterThan(
        actIndex,
      );
    }
    checkTruth(steps, world, {
      hooks: ["echo"],
      times: turn.times,
      tools: calls.map((call, index) => ({
        call: call.id,
        path: files[index]!,
        ran: true,
      })),
    });
  }, HOOK_TIMEOUT);
});
