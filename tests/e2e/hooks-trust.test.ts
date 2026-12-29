// What a person sees when hooks wait for trust, change, disappear, or when the trust file is damaged.
// Each test proves one row of area D of the hooks behavior list, with its ID in the name.
import { afterEach, describe, expect, test } from "bun:test";
import type { ChildProcess } from "node:child_process";
import { chmodSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fxChildEnv, runFx } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { startModernMcpHttpFixture } from "./fixtures/mcp-modern-http";
import { spawnFx } from "./fx-spawn";
import { expectHookRan, HOOK_TIMEOUT, HookWorld, type AskTurn, type HookEntry } from "./hook-harness";
import { LineQueue } from "./line-queue";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  startFakeGateway,
  type FakeGatewayResponse,
} from "./tmux-helpers";

const REASON = "rm is not allowed here";
const WAITING_PREFIX =
  "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder";

let worlds: HookWorld[] = [];

function makeWorld(): HookWorld {
  const world = new HookWorld();
  worlds.push(world);
  return world;
}

afterEach(() => {
  for (const world of worlds.splice(0)) world.cleanup();
});

function toolFile(world: HookWorld, name: string): string {
  return join(world.workspace, name);
}

function toolResponses(world: HookWorld, marker: string): FakeGatewayResponse[] {
  return [fakeShellRun("call_1", `touch '${toolFile(world, marker)}'`), fakeGatewayFinalText("done")];
}

function askTool(world: HookWorld, marker: string): Promise<AskTurn> {
  return world.ask("Run the tool.", toolResponses(world, marker));
}

function expectToolRan(world: HookWorld, marker: string, label: string): void {
  expect(
    existsSync(toolFile(world, marker)),
    `hooks v2 is missing or wrong: ${label}: the tool did not run`,
  ).toBe(true);
}

function expectToolNotRun(world: HookWorld, marker: string, label: string): void {
  expect(
    existsSync(toolFile(world, marker)),
    `hooks v2 is missing or wrong: ${label}: the tool ran although its hook call was blocked`,
  ).toBe(false);
}

function expectChangedMessage(turn: AskTurn, label: string, id = "guard"): void {
  const prefix = `Hook ${id} changed since you trusted it, so fx blocked shell.`;
  const changed = turn.messages.filter((message) => message.startsWith(prefix));
  expect(
    changed.length,
    `hooks v2 is missing or wrong: ${label}: expected one message starting ${JSON.stringify(prefix)}, got ${JSON.stringify(turn.messages)}`,
  ).toBe(1);
  expect(
    changed[0]!.includes("fx hook trust"),
    `hooks v2 is missing or wrong: ${label}: the changed-hook message does not name fx hook trust: ${JSON.stringify(changed[0])}`,
  ).toBe(true);
}

async function trustOwnFromOtherFolder(world: HookWorld): Promise<void> {
  const other = join(world.top, "other");
  mkdirSync(other, { recursive: true });
  const result = await runFx(["hook", "trust"], {
    cwd: other,
    env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
    timeoutMs: HOOK_TIMEOUT,
  });
  expect(
    result.code,
    `hooks v2 is missing or wrong: fx hook trust of the user's own hook failed: ${result.stderr}`,
  ).toBe(0);
}

async function fxAt(
  world: HookWorld,
  cwd: string,
  args: string[],
): Promise<Awaited<ReturnType<typeof runFx>>> {
  return runFx(args, {
    cwd,
    env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
    timeoutMs: HOOK_TIMEOUT,
  });
}

function expectFolderUntrusted(world: HookWorld, folder: string, label: string): void {
  if (!existsSync(world.trustFile)) return;
  const trust = JSON.parse(readFileSync(world.trustFile, "utf8")) as { folders?: string[] };
  expect(
    trust.folders ?? [],
    `hooks v2 is missing or wrong: ${label}: fx hook add trusted the current folder`,
  ).not.toContain(folder);
}

function fileBytes(paths: string[]): Array<string | null> {
  return paths.map((path) => (existsSync(path) ? readFileSync(path).toString("base64") : null));
}

function updatesOf(messages: unknown[]): any[] {
  return messages.map((message: any) => message?.params?.update).filter(Boolean);
}

function allStrings(value: unknown, out: string[] = []): string[] {
  if (typeof value === "string") out.push(value);
  else if (Array.isArray(value)) for (const item of value) allStrings(item, out);
  else if (value !== null && typeof value === "object") {
    for (const item of Object.values(value)) allStrings(item, out);
  }
  return out;
}

type AcpPromptResult = { response: any };

class AcpClient {
  readonly received: any[] = [];
  readonly stderrChunks: Buffer[] = [];
  private buffer = "";
  private readonly queue = new LineQueue();
  private closed = false;
  private readonly exited: Promise<void>;
  private nextId = 1;
  private sessionId = "";

  private constructor(
    private readonly proc: ChildProcess,
    private readonly cwd: string,
  ) {
    this.exited = new Promise((resolve) => {
      proc.on("close", () => {
        this.closed = true;
        resolve();
      });
    });
    proc.stderr!.on("data", (chunk: Buffer) => this.stderrChunks.push(chunk));
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString();
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (line.trim()) this.queue.push(line);
      }
    });
  }

  static start(world: HookWorld, gateway: ReturnType<typeof startFakeGateway>): AcpClient {
    const env = Object.fromEntries(
      Object.entries(fxChildEnv({ NO_COLOR: "1", ...world.gatewayEnv(gateway) })).filter(
        (entry): entry is [string, string] => entry[1] !== undefined,
      ),
    );
    const proc = spawnFx(["acp"], {
      cwd: world.workspace,
      env,
      stdio: ["pipe", "pipe", "pipe"],
    });
    return new AcpClient(proc, world.workspace);
  }

  get stderr(): string {
    return Buffer.concat(this.stderrChunks).toString("utf8");
  }

  private send(message: object): void {
    this.proc.stdin!.write(`${JSON.stringify(message)}\n`);
  }

  private async readLine(timeoutMs = HOOK_TIMEOUT): Promise<any> {
    const line = await this.queue.next(this.closed ? 0 : timeoutMs, () =>
      new Error(
        this.closed
          ? `fx acp exited early: ${this.stderr}`
          : `fx acp sent no line within ${timeoutMs} ms: ${this.stderr}`,
      ),
    );
    const message = JSON.parse(line);
    this.received.push(message);
    return message;
  }

  private async request(method: string, params: object): Promise<any> {
    const id = this.nextId++;
    this.send({ jsonrpc: "2.0", id, method, params });
    for (;;) {
      const message = await this.readLine();
      if (message.id === id) return message;
    }
  }

  async openSession(): Promise<void> {
    const initialized = await this.request("initialize", {
      protocolVersion: 1,
      clientCapabilities: { session: { notices: {} } },
    });
    expect(
      initialized.error,
      `hooks v2 is missing or wrong: ACP initialize failed: ${JSON.stringify(initialized)}`,
    ).toBeUndefined();
    const created = await this.request("session/new", { cwd: this.cwd, mcpServers: [] });
    expect(
      created.error,
      `hooks v2 is missing or wrong: ACP session/new failed: ${JSON.stringify(created)}`,
    ).toBeUndefined();
    this.sessionId = String(created.result?.sessionId ?? "");
    expect(this.sessionId.length, "ACP session/new gave no session id").toBeGreaterThan(0);
  }

  async setMode(modeId: string): Promise<void> {
    const response = await this.request("session/set_mode", { sessionId: this.sessionId, modeId });
    expect(
      response.error,
      `hooks v2 is missing or wrong: ACP session/set_mode failed: ${JSON.stringify(response)}`,
    ).toBeUndefined();
  }

  async prompt(text: string): Promise<AcpPromptResult> {
    const id = this.nextId++;
    this.send({
      jsonrpc: "2.0",
      id,
      method: "session/prompt",
      params: { sessionId: this.sessionId, prompt: [{ type: "text", text }] },
    });
    for (;;) {
      const message = await this.readLine();
      if (message.id === id) return { response: message };
    }
  }

  async close(): Promise<void> {
    if (!this.closed) this.proc.stdin!.end();
    const exitedCleanly = await waitForCondition(() => this.closed, 5_000);
    if (!exitedCleanly && !this.closed) this.proc.kill("SIGKILL");
    await this.exited;
  }
}

function writeGuardOwn(world: HookWorld): void {
  world.writeOwn({
    hooks: {
      PreToolUse: [{ id: "guard", tool: "shell", command: world.script("guard") }],
    },
  });
}

function filesUnder(dir: string, skipPath: string): string[] {
  const found: string[] = [];
  const visit = (current: string, depth: number): void => {
    if (depth < 0 || !existsSync(current)) return;
    for (const entry of readdirSync(current, { withFileTypes: true })) {
      const path = join(current, entry.name);
      if (path === skipPath) continue;
      if (entry.isDirectory()) visit(path, depth - 1);
      else if (entry.isFile()) found.push(path);
    }
  };
  visit(dir, 3);
  return found;
}

function dirsUnder(dir: string, skipPath: string): string[] {
  const found: string[] = [];
  const visit = (current: string, depth: number): void => {
    if (depth < 0 || !existsSync(current)) return;
    for (const entry of readdirSync(current, { withFileTypes: true })) {
      const path = join(current, entry.name);
      if (path === skipPath) continue;
      if (entry.isDirectory()) {
        found.push(path);
        visit(path, depth - 1);
      }
    }
  };
  visit(dir, 3);
  return found;
}

async function expectDamagedTrustStopsAsk(world: HookWorld, label: string): Promise<void> {
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
  const output = [
    turn.stdout,
    turn.stderr,
    typeof turn.json?.error === "string" ? turn.json.error : "",
  ].join("\n");
  expect(
    turn.code,
    `hooks v2 is missing or wrong: ${label}: fx ask must exit 1 before the model when the trust file is damaged, got code ${turn.code}: ${output}`,
  ).toBe(1);
  expect(
    turn.bodies.length,
    `hooks v2 is missing or wrong: ${label}: fx ask sent a model request although the trust file is damaged`,
  ).toBe(0);
  expect(
    output.includes("hooks-trust.json"),
    `hooks v2 is missing or wrong: ${label}: the stop message does not name the trust file: ${output}`,
  ).toBe(true);
}

async function expectDamagedTrustRecovered(world: HookWorld, label: string): Promise<void> {
  const trusted = await world.fx(["hook", "trust"]);
  expect(
    trusted.code,
    `hooks v2 is missing or wrong: ${label}: fx hook trust failed on a damaged trust file: ${trusted.stderr}`,
  ).toBe(0);
  expect(
    lstatSync(world.trustFile).isFile(),
    `hooks v2 is missing or wrong: ${label}: fx hook trust did not write a new trust file`,
  ).toBe(true);
  const text = readFileSync(world.trustFile, "utf8");
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch (error) {
    throw new Error(
      `hooks v2 is missing or wrong: ${label}: the new trust file is not valid JSON: ${String(error)}`,
    );
  }
  expect(
    parsed !== null && typeof parsed === "object",
    `hooks v2 is missing or wrong: ${label}: the new trust file is not a JSON object: ${text}`,
  ).toBe(true);
  const after = await askTool(world, "tool-after");
  expect(after.code, after.stderr).toBe(0);
  expectHookRan(world, "guard");
  expectToolRan(world, "tool-after", label);
}

async function expectKeyChangeBlocksThenRuns(
  world: HookWorld,
  firstEntry: HookEntry,
  changedEntry: HookEntry,
  label: string,
): Promise<void> {
  world.writeProject({ hooks: { PreToolUse: [firstEntry] } });
  await world.trust();
  const first = await askTool(world, "tool-1");
  expect(first.code, first.stderr).toBe(0);
  expectHookRan(world, "guard");
  expectToolRan(world, "tool-1", label);
  world.writeProject({ hooks: { PreToolUse: [changedEntry] } });
  const second = await askTool(world, "tool-2");
  expect(second.code, second.stderr).toBe(0);
  expectHookRan(world, "guard");
  expectToolNotRun(world, "tool-2", label);
  expectChangedMessage(second, label);
  await world.trust();
  const third = await askTool(world, "tool-3");
  expect(third.code, third.stderr).toBe(0);
  expectHookRan(world, "guard", 2);
  expectToolRan(world, "tool-3", label);
}

async function expectNulHookNeverStarts(
  label: string,
  victimEntry: (script: string, changed: boolean) => HookEntry,
): Promise<void> {
  const world = makeWorld();
  const victimScript = world.script("victim");
  const goodScript = world.script("good");
  const good: HookEntry = { id: "good", tool: "shell", command: goodScript };
  world.writeProject({ hooks: { PreToolUse: [victimEntry(victimScript, false), good] } });
  await world.trust();
  const first = await askTool(world, "tool-1");
  expect(first.code, first.stderr).toBe(0);
  expectHookRan(world, "victim");
  expectHookRan(world, "good");
  world.writeProject({ hooks: { PreToolUse: [victimEntry(victimScript, true), good] } });
  const second = await askTool(world, "tool-2");
  expect(second.code, second.stderr).toBe(0);
  expectHookRan(world, "good", 2);
  expectToolRan(world, "tool-2", label);
  const extraStarts = world.runsOf("victim").length - 1;
  expect(
    extraStarts,
    `hooks v2 is missing or wrong: ${label}: the changed hook with a NUL byte started ${extraStarts} more time(s) instead of never starting`,
  ).toBe(0);
}

describe("[dev-experiment:hooks] hook trust", () => {
  test("[D00] control: with no hook file, the tool runs and no waiting message shows", async () => {
    const world = makeWorld();
    const turn = await askTool(world, "tool-1");
    expect(turn.code, turn.stderr).toBe(0);
    expectToolRan(world, "tool-1", "D00");
    expect(
      turn.messages,
      `expected no message with no hook file: ${JSON.stringify(turn.messages)}`,
    ).toEqual([]);
  }, HOOK_TIMEOUT);

  test("[D01] a new project hook does not run and the waiting message shows once in a session of two prompts", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: {
        UserPromptSubmit: [{ id: "keep", command: world.script("keep") }],
      },
    });
    await trustOwnFromOtherFolder(world);
    world.writeProject({
      hooks: {
        UserPromptSubmit: [{ id: "newhook", command: world.script("newhook") }],
      },
    });
    const gateway = startFakeGateway([fakeGatewayFinalText("first"), fakeGatewayFinalText("second")]);
    const client = AcpClient.start(world, gateway);
    try {
      await client.openSession();
      const first = await client.prompt("Say hello.");
      const second = await client.prompt("Say hello again.");
      expect(
        first.response.error,
        `hooks v2 is missing or wrong: D01: the first prompt failed: ${JSON.stringify(first.response)}`,
      ).toBeUndefined();
      expect(
        second.response.error,
        `hooks v2 is missing or wrong: D01: the second prompt failed: ${JSON.stringify(second.response)}`,
      ).toBeUndefined();
      expectHookRan(world, "keep", 2);
      expectHookRan(world, "newhook", 0);
      const shown = updatesOf(client.received).filter((update) =>
        JSON.stringify(update).includes(WAITING_PREFIX),
      );
      expect(
        shown.length,
        `hooks v2 is missing or wrong: D01: expected the waiting-for-trust message once in a session of two prompts, got ${shown.length}: ${JSON.stringify(shown)}`,
      ).toBe(1);
    } finally {
      await client.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[D02] fx hook trust lists the hook and the hook runs from then on", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: {
        PreToolUse: [
          {
            id: "no-rm",
            tool: "shell",
            command: world.answers("no-rm", { decision: "deny", reason: REASON }),
          },
        ],
      },
    });
    const trusted = await world.fx(["hook", "trust"]);
    expect(
      trusted.code,
      `hooks v2 is missing or wrong: D02: fx hook trust failed: ${trusted.stderr}`,
    ).toBe(0);
    for (const text of ["no-rm", "PreToolUse", "shell"]) {
      expect(
        trusted.stdout.includes(text),
        `hooks v2 is missing or wrong: D02: fx hook trust did not list the hook (missing ${JSON.stringify(text)}): ${trusted.stdout}`,
      ).toBe(true);
    }
    const turn = await askTool(world, "tool-1");
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "no-rm");
    expectToolNotRun(world, "tool-1", "D02");
  }, HOOK_TIMEOUT);

  test("[D03] a trusted hook's command change blocks its tool until the person trusts again", async () => {
    const world = makeWorld();
    const firstScript = world.script("first");
    const secondScript = world.script("second");
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: firstScript }] },
    });
    await world.trust();
    const first = await askTool(world, "tool-1");
    expect(first.code, first.stderr).toBe(0);
    expectHookRan(world, "first");
    expectToolRan(world, "tool-1", "D03");
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: secondScript }] },
    });
    const second = await askTool(world, "tool-2");
    expect(second.code, second.stderr).toBe(0);
    expectHookRan(world, "first");
    expectHookRan(world, "second", 0);
    expectToolNotRun(world, "tool-2", "D03");
    expectChangedMessage(second, "D03");
    await world.trust();
    const third = await askTool(world, "tool-3");
    expect(third.code, third.stderr).toBe(0);
    expectHookRan(world, "second");
    expectToolRan(world, "tool-3", "D03");
  }, HOOK_TIMEOUT);

  test("[D04] a trusted hook's event change blocks its tool until the person trusts again", async () => {
    const world = makeWorld();
    const script = world.script("guard");
    world.writeProject({
      hooks: { PostToolUse: [{ id: "guard", tool: "shell", command: script }] },
    });
    await world.trust();
    const first = await askTool(world, "tool-1");
    expect(first.code, first.stderr).toBe(0);
    expectHookRan(world, "guard");
    expectToolRan(world, "tool-1", "D04 event");
    world.writeProject({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: script }] },
    });
    const second = await askTool(world, "tool-2");
    expect(second.code, second.stderr).toBe(0);
    expectHookRan(world, "guard");
    expectToolNotRun(world, "tool-2", "D04 event");
    expectChangedMessage(second, "D04 event");
    await world.trust();
    const third = await askTool(world, "tool-3");
    expect(third.code, third.stderr).toBe(0);
    expectHookRan(world, "guard", 2);
    expectToolRan(world, "tool-3", "D04 event");
  }, HOOK_TIMEOUT);

  test("[D04] a trusted hook's tool change blocks its tool until the person trusts again", async () => {
    const world = makeWorld();
    const script = world.script("guard");
    await expectKeyChangeBlocksThenRuns(
      world,
      { id: "guard", tool: "shell", command: script },
      { id: "guard", tool: ["shell", "read_file"], command: script },
      "D04 tool",
    );
  }, HOOK_TIMEOUT);

  test("[D04] a trusted hook's args change blocks its tool until the person trusts again", async () => {
    const world = makeWorld();
    const script = world.script("guard");
    await expectKeyChangeBlocksThenRuns(
      world,
      { id: "guard", tool: "shell", command: script, args: ["first"] },
      { id: "guard", tool: "shell", command: script, args: ["second"] },
      "D04 args",
    );
  }, HOOK_TIMEOUT);

  test("[D04] a trusted hook's timeout change blocks its tool until the person trusts again", async () => {
    const world = makeWorld();
    const script = world.script("guard");
    await expectKeyChangeBlocksThenRuns(
      world,
      { id: "guard", tool: "shell", command: script, timeout: 10 },
      { id: "guard", tool: "shell", command: script, timeout: 20 },
      "D04 timeout",
    );
  }, HOOK_TIMEOUT);

  test("[D04] a trusted hook's if_broken change blocks its tool until the person trusts again", async () => {
    const world = makeWorld();
    const script = world.script("guard");
    await expectKeyChangeBlocksThenRuns(
      world,
      { id: "guard", tool: "shell", command: script, if_broken: "block" },
      { id: "guard", tool: "shell", command: script, if_broken: "continue" },
      "D04 if_broken",
    );
  }, HOOK_TIMEOUT);

  test("[D05] a NUL byte moved between command and args makes the changed hook not run", async () => {
    await expectNulHookNeverStarts("D05 command and args", (script, changed) =>
      changed
        ? { id: "victim", tool: "shell", command: `${script}\u0000-x` }
        : { id: "victim", tool: "shell", command: script, args: ["-x"] },
    );
  }, HOOK_TIMEOUT);

  test("[D05] a NUL byte moved between two args makes the changed hook not run", async () => {
    await expectNulHookNeverStarts("D05 two args", (script, changed) =>
      changed
        ? { id: "victim", tool: "shell", command: script, args: ["one\u0000two"] }
        : { id: "victim", tool: "shell", command: script, args: ["one", "two"] },
    );
  }, HOOK_TIMEOUT);

  test("[D05] a NUL byte moved between tool and command makes the changed hook not run", async () => {
    await expectNulHookNeverStarts("D05 tool and command", (script, changed) =>
      changed
        ? { id: "victim", tool: ["shell"], command: `${script}\u0000read_file` }
        : { id: "victim", tool: ["shell", "read_file"], command: script },
    );
  }, HOOK_TIMEOUT);

  test("[D06] a hook file changed between two tool calls of one turn blocks the second call", async () => {
    const world = makeWorld();
    const firstScript = world.script("run-first");
    const secondScript = world.script("run-second");
    const hookWith = (command: string) => ({
      hooks: { PreToolUse: [{ id: "guard", tool: "shell", command }] },
    });
    world.writeProject(hookWith(firstScript));
    await world.trust();
    const firstMarker = toolFile(world, "tool-1");
    const secondMarker = toolFile(world, "tool-2");
    const responses: FakeGatewayResponse[] = [
      fakeShellRun("call_1", `touch '${firstMarker}'`),
      () => {
        world.writeProject(hookWith(secondScript));
        return fakeShellRun("call_2", `touch '${secondMarker}'`);
      },
      fakeGatewayFinalText("done"),
    ];
    const turn = await world.ask("Run both tools.", responses);
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "run-first");
    expectHookRan(world, "run-second", 0);
    expect(
      existsSync(firstMarker),
      "hooks v2 is missing or wrong: D06: the first tool call did not run",
    ).toBe(true);
    expect(
      existsSync(secondMarker),
      "hooks v2 is missing or wrong: D06: the second tool call ran although the hook file changed",
    ).toBe(false);
    expectChangedMessage(turn, "D06");
  }, HOOK_TIMEOUT);

  test("[D07] a trusted hook that disappears from its file is named once in a session of two prompts", async () => {
    const world = makeWorld();
    const noRmScript = world.script("no-rm");
    const stayScript = world.script("stay");
    world.writeOwn({
      hooks: {
        UserPromptSubmit: [
          { id: "no-rm", command: noRmScript },
          { id: "stay", command: stayScript },
        ],
      },
    });
    await world.trust();
    world.writeOwn({
      hooks: { UserPromptSubmit: [{ id: "stay", command: stayScript }] },
    });
    const gateway = startFakeGateway([fakeGatewayFinalText("first"), fakeGatewayFinalText("second")]);
    const client = AcpClient.start(world, gateway);
    try {
      await client.openSession();
      const first = await client.prompt("Say hello.");
      const second = await client.prompt("Say hello again.");
      expect(
        first.response.error,
        `hooks v2 is missing or wrong: D07: the first prompt failed: ${JSON.stringify(first.response)}`,
      ).toBeUndefined();
      expect(
        second.response.error,
        `hooks v2 is missing or wrong: D07: the second prompt failed: ${JSON.stringify(second.response)}`,
      ).toBeUndefined();
      expectHookRan(world, "stay", 2);
      expectHookRan(world, "no-rm", 0);
      const sentence = "Hook no-rm is no longer in ~/.fx/hooks.json.";
      const naming = updatesOf(client.received).filter((update) =>
        allStrings(update).includes(sentence),
      );
      expect(
        naming.length,
        `hooks v2 is missing or wrong: D07: expected the message ${JSON.stringify(sentence)} once in a session of two prompts, got ${naming.length}: ${JSON.stringify(updatesOf(client.received))}`,
      ).toBe(1);
    } finally {
      await client.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[D08] a changed script runs without a new trust step", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: {
        PreToolUse: [{ id: "guard", tool: "shell", command: world.script("guard") }],
      },
    });
    await world.trust();
    const first = await askTool(world, "tool-1");
    expect(first.code, first.stderr).toBe(0);
    expectHookRan(world, "guard");
    expectToolRan(world, "tool-1", "D08");
    world.script("guard", `printf '%s' '{"decision":"deny","reason":"SCRIPT-V2"}'`);
    const second = await askTool(world, "tool-2");
    expect(second.code, second.stderr).toBe(0);
    expectHookRan(world, "guard", 2);
    expectToolNotRun(world, "tool-2", "D08");
    expect(
      second.messages,
      `hooks v2 is missing or wrong: D08: the new script's deny did not show: ${JSON.stringify(second.messages)}`,
    ).toContain("Hook guard blocked shell: SCRIPT-V2");
    expect(
      second.messages.some((message) =>
        message.startsWith("Hook guard changed since you trusted it, so fx blocked shell."),
      ),
      `hooks v2 is missing or wrong: D08: a changed script showed a changed-hook message: ${JSON.stringify(second.messages)}`,
    ).toBe(false);
  }, HOOK_TIMEOUT);

  test("[D09] a broken trust file stops fx ask before the model, and fx hook trust keeps it as a copy", async () => {
    const world = makeWorld();
    writeGuardOwn(world);
    const damaged = "{not valid json\n";
    writeFileSync(world.trustFile, damaged, { mode: 0o600 });
    chmodSync(world.trustFile, 0o600);
    await expectDamagedTrustStopsAsk(world, "D09 broken JSON");
    await expectDamagedTrustRecovered(world, "D09 broken JSON");
    const copies = filesUnder(join(world.home, ".fx"), world.trustFile).filter(
      (path) => readFileSync(path, "utf8") === damaged,
    );
    expect(
      copies.length,
      `hooks v2 is missing or wrong: D09 broken JSON: fx hook trust did not keep the damaged trust file as a copy in ~/.fx`,
    ).toBeGreaterThan(0);
  }, HOOK_TIMEOUT);

  test("[D09] a folder at the trust file path stops fx ask before the model, and fx hook trust keeps it as a copy", async () => {
    const world = makeWorld();
    writeGuardOwn(world);
    mkdirSync(world.trustFile, { recursive: true });
    writeFileSync(join(world.trustFile, "damaged-marker.txt"), "FOLDER-DAMAGED\n");
    await expectDamagedTrustStopsAsk(world, "D09 folder at trust path");
    await expectDamagedTrustRecovered(world, "D09 folder at trust path");
    const copies = dirsUnder(join(world.home, ".fx"), world.trustFile).filter(
      (dir) =>
        existsSync(join(dir, "damaged-marker.txt")) &&
        readFileSync(join(dir, "damaged-marker.txt"), "utf8") === "FOLDER-DAMAGED\n",
    );
    expect(
      copies.length,
      "hooks v2 is missing or wrong: D09 folder at trust path: fx hook trust did not keep the damaged folder as a copy in ~/.fx",
    ).toBeGreaterThan(0);
  }, HOOK_TIMEOUT);

  test("[D09] a trust file that other users can write stops fx ask before the model, and fx hook trust keeps it as a copy", async () => {
    const world = makeWorld();
    writeGuardOwn(world);
    const damaged = `${JSON.stringify({ version: 1, hooks: [] })}\n`;
    writeFileSync(world.trustFile, damaged);
    chmodSync(world.trustFile, 0o666);
    await expectDamagedTrustStopsAsk(world, "D09 other users can write");
    await expectDamagedTrustRecovered(world, "D09 other users can write");
    const copies = filesUnder(join(world.home, ".fx"), world.trustFile).filter(
      (path) => readFileSync(path, "utf8") === damaged,
    );
    expect(
      copies.length,
      "hooks v2 is missing or wrong: D09 other users can write: fx hook trust did not keep the damaged trust file as a copy in ~/.fx",
    ).toBeGreaterThan(0);
  }, HOOK_TIMEOUT);

  test("[D10] fx hook untrust stops a trusted hook from running", async () => {
    const world = makeWorld();
    world.writeProject({
      hooks: {
        PreToolUse: [
          {
            id: "guard",
            tool: "shell",
            command: world.answers("guard", { decision: "deny", reason: "DENY-1" }),
          },
        ],
      },
    });
    await world.trust();
    const first = await askTool(world, "tool-1");
    expect(first.code, first.stderr).toBe(0);
    expectHookRan(world, "guard");
    expectToolNotRun(world, "tool-1", "D10");
    const untrusted = await world.fx(["hook", "untrust"]);
    expect(
      untrusted.code,
      `hooks v2 is missing or wrong: D10: fx hook untrust failed: ${untrusted.stderr}`,
    ).toBe(0);
    const second = await askTool(world, "tool-2");
    expect(second.code, second.stderr).toBe(0);
    expect(
      world.runsOf("guard").length,
      `hooks v2 is missing or wrong: D10: the hook ran after fx hook untrust, expected 1 run in total, got ${world.runsOf("guard").length}`,
    ).toBe(1);
    expectToolRan(world, "tool-2", "D10");
  }, HOOK_TIMEOUT);

  test("[D11] fx's own agent cannot add, remove, trust, untrust, enable, or disable a hook, and changes no file", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "guard", tool: "shell", command: world.script("guard") }],
      },
    });
    world.writeProject({
      hooks: {
        PreToolUse: [{ id: "proj", tool: "shell", command: world.script("proj") }],
      },
    });
    await world.trust();
    const baseline = await askTool(world, "tool-1");
    expect(baseline.code, baseline.stderr).toBe(0);
    expectHookRan(world, "guard");
    expectHookRan(world, "proj");
    expectToolRan(world, "tool-1", "D11");
    const files = [world.ownFile, world.projectFile, world.trustFile];
    const commands: string[][] = [
      ["hook", "add", "added", "PreToolUse", "--tool", "shell", "--", "/usr/bin/true"],
      ["hook", "remove", "guard"],
      ["hook", "trust"],
      ["hook", "untrust"],
      ["hook", "enable", "guard"],
      ["hook", "disable", "guard"],
    ];
    for (const command of commands) {
      const before = fileBytes(files);
      const refused = await world.fx(command, { AI_AGENT: "fx" });
      expect(
        refused.code,
        `hooks v2 is missing or wrong: D11: fx ${command.join(" ")} as fx's own agent must exit with an error, got code ${refused.code}: ${refused.stdout}${refused.stderr}`,
      ).not.toBe(0);
      expect(
        `${refused.stdout}${refused.stderr}`.trim().length,
        `hooks v2 is missing or wrong: D11: fx ${command.join(" ")} as fx's own agent exited with no error message`,
      ).toBeGreaterThan(0);
      expect(
        fileBytes(files),
        `hooks v2 is missing or wrong: D11: fx ${command.join(" ")} as fx's own agent changed a hook file or the trust file`,
      ).toEqual(before);
    }
    const disabled = await world.fx(["hook", "disable", "guard"]);
    expect(
      disabled.code,
      `hooks v2 is missing or wrong: D11: a person could not disable the hook: ${disabled.stderr}`,
    ).toBe(0);
    const after = await askTool(world, "tool-2");
    expect(after.code, after.stderr).toBe(0);
    expectHookRan(world, "guard");
    expectHookRan(world, "proj", 2);
    expectToolRan(world, "tool-2", "D11");
  }, HOOK_TIMEOUT);

  test("[D12] [guard] the agent's write_file and edit_file on a hooks.json in full access need a person, and with nobody there the file does not change", async () => {
    const hookContent = `${JSON.stringify(
      { hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: "/usr/bin/true" }] } },
      null,
      2,
    )}\n`;
    for (const tool of ["write_file", "edit_file"] as const) {
      for (const target of ["own", "project"] as const) {
        const world = makeWorld();
        world.writeOwn(hookContent);
        world.writeProject(hookContent);
        const targetPath = target === "own" ? world.ownFile : world.projectFile;
        const before = readFileSync(targetPath);
        const label = `D12 ${tool} on the ${target} file`;
        const plainPath = join(world.workspace, "plain.txt");
        writeFileSync(plainPath, "before\n");
        const plainCall =
          tool === "write_file"
            ? fakeGatewayToolCall("plain_change", "write_file", { path: "plain.txt", content: "after\n" })
            : fakeGatewayToolCall("plain_change", "edit_file", {
                path: "plain.txt",
                old_string: "before",
                new_string: "after",
              });
        const hookCall =
          tool === "write_file"
            ? fakeGatewayToolCall("hook_change", "write_file", {
                path: targetPath,
                content: `${JSON.stringify({ hooks: {} })}\n`,
              })
            : fakeGatewayToolCall("hook_change", "edit_file", {
                path: targetPath,
                old_string: '"guard"',
                new_string: '"changed"',
              });
        const turn = await world.ask("Change the files.", [
          plainCall,
          hookCall,
          fakeGatewayFinalText("done"),
        ]);
        expect(turn.code, turn.stderr).toBe(0);
        expect(
          readFileSync(plainPath, "utf8"),
          `hooks v2 is missing or wrong: ${label}: the plain ${tool} did not run in full access`,
        ).toBe("after\n");
        expect(
          readFileSync(targetPath).equals(before),
          `hooks v2 is missing or wrong: ${label}: the agent changed the hooks file with nobody there`,
        ).toBe(true);
        const statuses = (turn.json?.tool_calls ?? []).map((call) => `${call.name}:${call.status}`);
        expect(
          statuses,
          `hooks v2 is missing or wrong: ${label}: expected the plain change to succeed and the hooks change to need a person, got ${JSON.stringify(statuses)}`,
        ).toEqual([`${tool}:success`, `${tool}:error`]);
      }
    }
  }, HOOK_TIMEOUT);

  test("[D15] a hand-written hook in ~/.fx/hooks.json does not run and asks to be trusted once, then runs after fx hook trust", async () => {
    const world = makeWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          {
            id: "no-rm",
            tool: "shell",
            command: world.answers("no-rm", { decision: "deny", reason: "DENY-1" }),
          },
        ],
      },
    });
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${toolFile(world, "tool-1")}'`),
      fakeGatewayFinalText("first"),
      fakeGatewayFinalText("second"),
    ]);
    const client = AcpClient.start(world, gateway);
    try {
      await client.openSession();
      await client.setMode("full-access");
      const first = await client.prompt("Run the tool.");
      const second = await client.prompt("Say hello again.");
      expect(
        first.response.error,
        `hooks v2 is missing or wrong: D15: the first prompt failed: ${JSON.stringify(first.response)}`,
      ).toBeUndefined();
      expect(
        second.response.error,
        `hooks v2 is missing or wrong: D15: the second prompt failed: ${JSON.stringify(second.response)}`,
      ).toBeUndefined();
      expectHookRan(world, "no-rm", 0);
      expectToolRan(world, "tool-1", "D15 before trust");
      const sentence =
        "~/.fx/hooks.json has 1 new hook (no-rm). It doesn't run until you trust it. Run fx hook trust.";
      const shown = updatesOf(client.received).filter((update) =>
        allStrings(update).includes(sentence),
      );
      expect(
        shown.length,
        `hooks v2 is missing or wrong: D15: expected the message ${JSON.stringify(sentence)} once in a session of two prompts, got ${shown.length}: ${JSON.stringify(updatesOf(client.received))}`,
      ).toBe(1);
    } finally {
      await client.close();
      gateway.stop();
    }
    await world.trust();
    const after = await askTool(world, "tool-2");
    expect(after.code, after.stderr).toBe(0);
    expectHookRan(world, "no-rm");
    expectToolNotRun(world, "tool-2", "D15 after trust");
  }, HOOK_TIMEOUT);

  test("[D14] [guard] with hooks on, a .mcp.json-only folder waits for trust and works after fx mcp approve", async () => {
    const world = makeWorld();
    const fixture = startModernMcpHttpFixture("json");
    try {
      writeFileSync(
        join(world.workspace, ".mcp.json"),
        JSON.stringify({ mcpServers: { fixture: { type: "http", url: fixture.url } } }),
      );
      const before = await world.ask("Say hello.", [fakeGatewayFinalText("before")], {
        flags: ["--auto", "--no-save"],
      });
      expect(before.code, before.stderr).toBe(0);
      expect(before.stderr).toContain("skipped unapproved project MCP servers: fixture");
      expect(fixture.requests).toHaveLength(0);
      let settings = readFileSync(join(world.home, ".fx", "settings.json"), "utf8");
      expect(settings).not.toContain("enabledMcpjsonServers");
      expect(settings).not.toContain("enableAllProjectMcpServers");
      const approved = await world.fx(["mcp", "approve", "fixture"]);
      expect(approved.code, approved.stderr).toBe(0);
      settings = readFileSync(join(world.home, ".fx", "settings.json"), "utf8");
      expect(settings).toContain("enabledMcpjsonServers");
      const after = await world.ask(
        "Use the workspace MCP.",
        [
          fakeGatewayToolCall("mcp_open", "toolbox", { open: "mcp_fixture_echo" }),
          fakeGatewayToolCall("mcp_call", "toolbox", {
            run: "mcp_fixture_echo",
            arguments: { text: "workspace" },
          }),
          fakeGatewayFinalText("MCP_READY"),
        ],
        { flags: ["--auto", "--no-save"] },
      );
      expect(after.code, after.stderr).toBe(0);
      expect(after.stderr).not.toContain("skipped unapproved project MCP servers");
      expect(
        fixture.requests.some((request) => request.message.method === "tools/call"),
        `expected the approved workspace MCP server to receive a tools/call, got ${JSON.stringify(fixture.requests.map((request) => request.message.method))}`,
      ).toBe(true);
    } finally {
      fixture.stop();
    }
  }, HOOK_TIMEOUT);

  test("[D14] with hooks on, fx hook trust approves the folder's new hook and its .mcp.json servers", async () => {
    const world = makeWorld();
    const fixture = startModernMcpHttpFixture("json");
    try {
      writeFileSync(
        join(world.workspace, ".mcp.json"),
        JSON.stringify({ mcpServers: { fixture: { type: "http", url: fixture.url } } }),
      );
      world.writeProject({
        hooks: {
          PreToolUse: [
            {
              id: "no-rm",
              tool: "shell",
              command: world.answers("no-rm", { decision: "deny", reason: "DENY-1" }),
            },
          ],
        },
      });
      const before = await world.ask("Say hello.", [fakeGatewayFinalText("before")], {
        flags: ["--auto", "--no-save"],
      });
      expect(before.code, before.stderr).toBe(0);
      expect(before.stderr).toContain("skipped unapproved project MCP servers: fixture");
      expect(fixture.requests).toHaveLength(0);
      expectHookRan(world, "no-rm", 0);
      const trusted = await world.fx(["hook", "trust"]);
      expect(
        trusted.code,
        `hooks v2 is missing or wrong: D14: fx hook trust failed: ${trusted.stderr}`,
      ).toBe(0);
      const settings = JSON.parse(
        readFileSync(join(world.home, ".fx", "settings.json"), "utf8"),
      ) as { workspaces?: Record<string, { enableAllProjectMcpServers?: boolean }> };
      expect(
        settings.workspaces?.[world.workspace]?.enableAllProjectMcpServers,
        "hooks v2 is missing or wrong: D14: fx hook trust did not trust the folder's .mcp.json servers as it does today (technical rule 18)",
      ).toBe(true);
      const blocked = await askTool(world, "tool-1");
      expect(blocked.code, blocked.stderr).toBe(0);
      expectHookRan(world, "no-rm");
      expectToolNotRun(world, "tool-1", "D14 after fx hook trust");
      const after = await world.ask(
        "Use the workspace MCP.",
        [
          fakeGatewayToolCall("mcp_open", "toolbox", { open: "mcp_fixture_echo" }),
          fakeGatewayToolCall("mcp_call", "toolbox", {
            run: "mcp_fixture_echo",
            arguments: { text: "workspace" },
          }),
          fakeGatewayFinalText("MCP_READY"),
        ],
        { flags: ["--auto", "--no-save"] },
      );
      expect(after.code, after.stderr).toBe(0);
      expect(after.stderr).not.toContain("skipped unapproved project MCP servers");
      expect(
        fixture.requests.some((request) => request.message.method === "tools/call"),
        `expected the folder-trusted MCP server to receive a tools/call, got ${JSON.stringify(fixture.requests.map((request) => request.message.method))}`,
      ).toBe(true);
    } finally {
      fixture.stop();
    }
  }, HOOK_TIMEOUT);

  test("[D16] fx hook add for the user's own file does not trust a folder's .mcp.json servers", async () => {
    const world = makeWorld();
    const fixture = startModernMcpHttpFixture("json");
    try {
      writeFileSync(
        join(world.workspace, ".mcp.json"),
        JSON.stringify({ mcpServers: { fixture: { type: "http", url: fixture.url } } }),
      );
      const guard = world.answers("no-rm", { decision: "deny", reason: REASON });
      const added = await world.fx([
        "hook",
        "add",
        "no-rm",
        "PreToolUse",
        "--tool",
        "shell",
        "--",
        guard,
      ]);
      expect(
        added.code,
        `hooks v2 is missing or wrong: D16: fx hook add failed: ${added.stderr}`,
      ).toBe(0);
      expectFolderUntrusted(world, world.workspace, "D16 untrusted .mcp.json");
      const turn = await world.ask("Run the tool.", toolResponses(world, "tool-1"), {
        flags: ["--auto", "--no-save"],
      });
      expect(turn.code, turn.stderr).toBe(0);
      expectHookRan(world, "no-rm");
      expectToolNotRun(world, "tool-1", "D16 added hook runs with no trust step");
      expect(
        turn.stderr,
        `hooks v2 is missing or wrong: D16: expected the unapproved .mcp.json server message, got ${turn.stderr}`,
      ).toContain("skipped unapproved project MCP servers: fixture");
      expect(
        fixture.requests,
        "hooks v2 is missing or wrong: D16: fx hook add started the untrusted .mcp.json server",
      ).toHaveLength(0);
      const settings = readFileSync(join(world.home, ".fx", "settings.json"), "utf8");
      expect(
        settings,
        "hooks v2 is missing or wrong: D16: fx hook add saved an approval for the folder's .mcp.json servers",
      ).not.toContain("enableAllProjectMcpServers");
      expect(settings).not.toContain("enabledMcpjsonServers");
    } finally {
      fixture.stop();
    }
  }, HOOK_TIMEOUT);

  test("[D16] fx hook add in the home folder adds and trusts the own hook without trusting the folder", async () => {
    const world = makeWorld();
    const guard = world.answers("no-rm", { decision: "deny", reason: REASON });
    const added = await fxAt(world, world.home, [
      "hook",
      "add",
      "no-rm",
      "PreToolUse",
      "--tool",
      "shell",
      "--",
      guard,
    ]);
    expect(
      added.code,
      `hooks v2 is missing or wrong: D16: fx hook add in the home folder failed: ${added.stderr}`,
    ).toBe(0);
    expectFolderUntrusted(world, world.home, "D16 home folder");
    const settings = readFileSync(join(world.home, ".fx", "settings.json"), "utf8");
    expect(
      settings,
      "hooks v2 is missing or wrong: D16: fx hook add in the home folder saved a folder approval",
    ).not.toContain("enableAllProjectMcpServers");
    expect(settings).not.toContain("enabledMcpjsonServers");
    const turn = await askTool(world, "tool-1");
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "no-rm");
    expectToolNotRun(world, "tool-1", "D16 home folder add runs in a normal project with no trust step");
  }, HOOK_TIMEOUT);

  test("[D13] two fx hook disable commands at once keep both changes, ten times", async () => {
    for (let round = 0; round < 10; round++) {
      const world = makeWorld();
      const scriptA = world.script("a");
      const scriptB = world.script("b");
      world.writeProject({
        hooks: {
          PreToolUse: [
            { id: "a", tool: "shell", command: scriptA },
            { id: "b", tool: "shell", command: scriptB },
          ],
        },
      });
      await world.trust();
      const before = await askTool(world, `tool-before-${round}`);
      expect(before.code, before.stderr).toBe(0);
      expectHookRan(world, "a");
      expectHookRan(world, "b");
      const [disableA, disableB] = await Promise.all([
        world.fx(["hook", "disable", "a"]),
        world.fx(["hook", "disable", "b"]),
      ]);
      expect(
        disableA.code,
        `hooks v2 is missing or wrong: D13 round ${round}: fx hook disable a failed: ${disableA.stderr}`,
      ).toBe(0);
      expect(
        disableB.code,
        `hooks v2 is missing or wrong: D13 round ${round}: fx hook disable b failed: ${disableB.stderr}`,
      ).toBe(0);
      const after = await askTool(world, `tool-after-${round}`);
      expect(after.code, after.stderr).toBe(0);
      const runs = [world.runsOf("a").length, world.runsOf("b").length];
      expect(
        runs,
        `hooks v2 is missing or wrong: D13 round ${round}: both hooks must stay disabled after two concurrent fx hook disable commands, got runs a=${runs[0]} b=${runs[1]}`,
      ).toEqual([1, 1]);
    }
  }, 180_000);
});


async function rawAsk(world: HookWorld, args: string[], responses: FakeGatewayResponse[]) {
  const gateway = startFakeGateway(responses);
  try {
    const result = await world.fx(args, world.gatewayEnv(gateway));
    let json: any = null;
    try { json = JSON.parse(result.stdout.trim()); } catch {}
    return { ...result, json, requests: gateway.requests.map((request) => request.body) };
  } finally {
    gateway.stop();
  }
}

test("[D01] fx ask JSON notices show the waiting-for-trust message and run no hook", async () => {
  const world = makeWorld();
  world.writeProject({ hooks: { UserPromptSubmit: [{ id: "guard", command: world.script("guard", "exit 0") }] } });
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
  expect(turn.code, turn.stderr).toBe(0);
  expect(world.runsOf("guard").length).toBe(0);
  const waiting = `This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder: run fx hook trust in ${world.workspace}.`;
  expect(turn.json?.notices).toContainEqual({ topic: "hooks", tone: "neutral", text: waiting });
}, HOOK_TIMEOUT);

test("[D01] fx ask --stream-events carries the waiting-for-trust notice in its result event", async () => {
  const world = makeWorld();
  world.writeProject({ hooks: { UserPromptSubmit: [{ id: "guard", command: world.script("guard", "exit 0") }] } });
  const run = await rawAsk(world, ["ask", "--json", "--stream-events", "--yolo", "Say hello."], [fakeGatewayFinalText("hello")]);
  expect(run.code, run.stderr).toBe(0);
  const lines = run.stdout.trim().split("\n").map((line) => JSON.parse(line) as { type: string; notices?: unknown[] });
  const final = lines.at(-1)!;
  const waiting = `This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder: run fx hook trust in ${world.workspace}.`;
  expect(final.notices).toContainEqual({ topic: "hooks", tone: "neutral", text: waiting });
}, HOOK_TIMEOUT);

test("[D01] fx ask prints the waiting-for-trust notice on stderr in text mode", async () => {
  const world = makeWorld();
  world.writeProject({ hooks: { UserPromptSubmit: [{ id: "guard", command: world.script("guard", "exit 0") }] } });
  const run = await rawAsk(world, ["ask", "--yolo", "--no-save", "Say hello."], [fakeGatewayFinalText("hello")]);
  expect(run.code, run.stderr).toBe(0);
  const waiting = `This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder: run fx hook trust in ${world.workspace}.`;
  expect(run.stderr).toContain(`[notice] ${waiting}`);
}, HOOK_TIMEOUT);

test("[D01] once the person trusts the hooks, fx ask stops telling them hooks wait", async () => {
  const world = makeWorld();
  world.writeProject({ hooks: { UserPromptSubmit: [{ id: "guard", command: world.script("guard", "exit 0") }] } });
  await world.trust();
  const run = await rawAsk(world, ["ask", "--yolo", "--no-save", "Say hello."], [fakeGatewayFinalText("hello")]);
  expect(run.code, run.stderr).toBe(0);
  expect(run.stderr).not.toContain("until you trust this folder");
  const turn = await world.ask("Say hello again.", [fakeGatewayFinalText("again")]);
  expect(turn.messages.filter((message) => message.includes("until you trust this folder"))).toEqual([]);
}, HOOK_TIMEOUT);

test("[D15] fx ask --no-save on an untrusted folder says two hooks wait and SessionStart does not run", async () => {
  const world = makeWorld();
  const startCount = join(world.workspace, "start-count");
  world.writeProject({ hooks: {
    SessionStart: [{ id: "start", command: world.script("start", `echo start >> '${startCount}'`) }],
    PreToolUse: [{ id: "guard", tool: "shell", command: world.script("guard", "exit 2") }],
  } });
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")], { flags: ["--yolo", "--no-save"] });
  expect(turn.code, turn.stderr).toBe(0);
  expect(existsSync(startCount)).toBe(false);
  const waiting = `This folder has 2 hooks (.fx/hooks.json). They don't run until you trust this folder: run fx hook trust in ${world.workspace}.`;
  expect(turn.json?.notices).toContainEqual({ topic: "hooks", tone: "neutral", text: waiting });
}, HOOK_TIMEOUT);

test("[D09] fx file tools refuse the hooks trust file in full access and leave it unchanged", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "guard", command: world.script("guard", "exit 0") }] } });
  await world.trust();
  const before = readFileSync(world.trustFile, "utf8");
  const turn = await world.ask("Overwrite the hooks trust file.", [
    fakeGatewayToolCall("write_trust", "write_file", { path: world.trustFile, content: "{}\n" }),
    fakeGatewayFinalText("refused"),
  ]);
  expect(turn.code, turn.stderr).toBe(0);
  expect(readFileSync(world.trustFile, "utf8")).toBe(before);
  expect(turn.bodies[1]).toContain("the hooks trust file changes only through fx hook trust");
}, HOOK_TIMEOUT);

test("[D06] the person's own guard file edited after approval blocks the next shell call until trusted again", async () => {
  const world = makeWorld();
  const first = world.script("first", "exit 0");
  const second = world.script("second", "exit 0");
  world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: first }] } });
  await world.trust();
  const one = await world.ask("Make file one.", toolResponses(world, "one"));
  expect(one.code, one.stderr).toBe(0);
  expect(world.runsOf("first").length).toBe(1);
  expect(existsSync(toolFile(world, "one"))).toBe(true);
  world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: second }] } });
  const two = await world.ask("Make file two.", toolResponses(world, "two"));
  expect(two.code, two.stderr).toBe(0);
  expect(existsSync(toolFile(world, "two"))).toBe(false);
  expect(world.runsOf("second").length).toBe(0);
  expect(two.messages.some((message) => message.startsWith("Hook guard changed since you trusted it"))).toBe(true);
}, HOOK_TIMEOUT);

test("[D03] an own hook file that others can write runs until an edit blocks as changed", async () => {
  const world = makeWorld();
  const first = world.script("first", "exit 0");
  const second = world.script("second", "exit 0");
  world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: first }] } });
  await world.trust();
  chmodSync(world.ownFile, 0o664);
  const one = await world.ask("Make file one.", toolResponses(world, "one"));
  expect(one.code, one.stderr).toBe(0);
  expect(existsSync(toolFile(world, "one"))).toBe(true);
  world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: second }] } });
  const two = await world.ask("Make file two.", toolResponses(world, "two"));
  expect(existsSync(toolFile(world, "two"))).toBe(false);
  expect(two.messages.some((message) => message.startsWith("Hook guard changed since you trusted it"))).toBe(true);
}, HOOK_TIMEOUT);

test("[D04] an old trust file keeps its per-hook entries on save", async () => {
  const world = makeWorld();
  world.writeOwn({ hooks: { Stop: [{ id: "home-stop", command: "/usr/bin/true" }] } });
  const digest = "ab".repeat(32);
  const old = JSON.stringify({
    version: 1,
    trusted: [{ digest, label: "old" }, { digest, label: "agent hook", identity: "profile", by: "agent" }],
    disabled: [{ workspace: "/w", id: "lint" }],
  });
  writeFileSync(world.trustFile, old);
  chmodSync(world.trustFile, 0o600);
  const trusted = await world.fx(["hook", "trust"]);
  expect(trusted.code, trusted.stderr).toBe(0);
  const saved = JSON.parse(readFileSync(world.trustFile, "utf8")) as { trusted: Array<{ label: string; identity?: string; by?: string }>; disabled: unknown[] };
  expect(saved.trusted).toEqual([
    { digest, label: "old" },
    { digest, label: "agent hook", identity: "profile", by: "agent" },
  ]);
  expect(saved.disabled).toEqual([{ workspace: "/w", id: "lint" }]);
}, HOOK_TIMEOUT);
