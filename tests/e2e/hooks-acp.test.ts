// Hooks in ACP sessions and subagents: the behaviors of area F of the hooks behavior list.
// Each test acts as an editor or a person does, and checks only what fx sends back.
import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fxChildEnv, runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { brokenRules, parseSteps } from "../tla/drivers/hooks/steps";
import { expectHookRan, HOOK_TIMEOUT, HookWorld } from "./hook-harness";
import { holdChildAnswerInOrder, logLines, savedSession, savedText } from "./saved-sessions";
import { liveProcessGroupPids, processAlive } from "./process-alive";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  localCreditsEnv,
  startDynamicFakeGateway,
  startFakeGateway,
} from "./tmux-helpers";
import {
  completion as configuredCompletion,
  createConfiguredProviderFixture,
  toolCompletion as configuredToolCompletion,
} from "./fixtures/chat-completions";

const REASON = "no shell here";
const PROMPT_REASON = "that prompt is not allowed";
const PROMPT_CONTEXT = "PROMPT-CTX-7";
const START_CONTEXT = "START-CTX-9";
const STOP_REASON = "keep going please";
const CHILD_DENY_REASON = "no shell in children";
const MAIN_PROMPT = "Delegate the marker report.";

let world: HookWorld;
afterEach(() => world.cleanup());

class AcpClient {
  private proc: ChildProcess;
  private buffer = "";
  private decoder = new TextDecoder();
  private stderrChunks: Buffer[] = [];
  private permissionOptionId: "allow_once" | "reject_once" = "reject_once";
  readonly messages: Array<{ at: number; message: any }> = [];
  pauseAfterToolCard = false;
  pausedOnToolCard = false;

  private constructor(proc: ChildProcess) {
    this.proc = proc;
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += this.decoder.decode(chunk, { stream: true });
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        const message = JSON.parse(line);
        this.messages.push({ at: Date.now(), message });
        if (
          this.pauseAfterToolCard &&
          !this.pausedOnToolCard &&
          message.method === "session/update" &&
          message.params?.update?.sessionUpdate === "tool_call"
        ) {
          this.pausedOnToolCard = true;
          this.proc.stdout!.destroy();
          // One chunk can hold the next message too; a client that stopped reading does not see it.
          return;
        }
        if (message.method === "session/request_permission" && message.id !== undefined) {
          this.send({
            jsonrpc: "2.0",
            id: message.id,
            result: { outcome: { outcome: "selected", optionId: this.permissionOptionId } },
          });
        }
      }
    });
    proc.stderr!.on("data", (chunk: Buffer) => {
      this.stderrChunks.push(chunk);
    });
  }

  static create(cwd: string, env: Record<string, string | undefined>): AcpClient {
    const merged: Record<string, string | undefined> = fxChildEnv({}, { keepCredentials: true });
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete merged[key];
      else merged[key] = value;
    }
    const childEnv = localCreditsEnv({
      ...merged,
      NO_COLOR: "1",
      PATH: merged.PATH ?? "",
    });
    return new AcpClient(spawnFx(["acp"], { cwd, env: childEnv, stdio: ["pipe", "pipe", "pipe"] }));
  }

  get stderr(): string {
    return Buffer.concat(this.stderrChunks).toString();
  }

  setPermissionOption(optionId: "allow_once" | "reject_once"): void {
    this.permissionOptionId = optionId;
  }

  send(message: object): void {
    this.proc.stdin!.write(JSON.stringify(message) + "\n");
  }

  responseEntry(id: number): { at: number; message: any } | undefined {
    return this.messages.find(
      ({ message }) => message.id === id && (message.result !== undefined || message.error !== undefined),
    );
  }

  async waitForResponse(id: number, timeoutMs = HOOK_TIMEOUT): Promise<{ at: number; message: any }> {
    let found: { at: number; message: any } | undefined;
    const ok = await waitForCondition(() => {
      found = this.responseEntry(id);
      return found !== undefined;
    }, timeoutMs, 10);
    if (!ok || !found) throw new Error(`no ACP response for id=${id}; stderr=${this.stderr}`);
    return found;
  }

  async request(method: string, params: object, id: number): Promise<any> {
    this.send({ jsonrpc: "2.0", id, method, params });
    return (await this.waitForResponse(id)).message;
  }

  async close(): Promise<void> {
    if (this.proc.exitCode !== null || this.proc.signalCode !== null) return;
    const exited = new Promise<void>((resolve) => this.proc.once("exit", () => resolve()));
    this.proc.stdin!.end();
    this.proc.kill("SIGTERM");
    const kill = setTimeout(() => this.proc.kill("SIGKILL"), 200);
    await exited;
    clearTimeout(kill);
  }
}

async function openSession(client: AcpClient, workspace: string, mode?: string): Promise<string> {
  const init = await client.request(
    "initialize",
    { protocolVersion: 1, clientCapabilities: { session: { notices: {} } } },
    1,
  );
  expect(init.error).toBeUndefined();
  const created = await client.request("session/new", { cwd: workspace, mcpServers: [] }, 2);
  expect(created.error).toBeUndefined();
  const sessionId = created.result?.sessionId as string;
  expect(typeof sessionId).toBe("string");
  if (mode) {
    const switched = await client.request("session/set_mode", { sessionId, modeId: mode }, 3);
    expect(switched.error).toBeUndefined();
  }
  return sessionId;
}

type AcpTurn = { at: number; message: any; updates: any[] };

async function runAcpPrompt(client: AcpClient, sessionId: string, id: number, text: string): Promise<AcpTurn> {
  const mark = client.messages.length;
  client.send({
    jsonrpc: "2.0",
    id,
    method: "session/prompt",
    params: { sessionId, prompt: [{ type: "text", text }] },
  });
  const entry = await client.waitForResponse(id);
  const updates = client.messages
    .slice(mark)
    .map(({ message }) => message)
    .filter((message: any) => message.method === "session/update")
    .map((message: any) => message.params?.update)
    .filter(Boolean);
  return { at: entry.at, message: entry.message, updates };
}

function hookInput(run: { stdin: string }): any {
  return JSON.parse(run.stdin);
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(contentText).join("");
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    return [value.text, value.value, value.content].map(contentText).join("");
  }
  return "";
}

function isChildRequest(body: string): boolean {
  return !body.includes('"name":"subagent"');
}

function isReportTurn(body: string): boolean {
  const latest = JSON.stringify(
    JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "",
  );
  return latest.includes("Subagent report (untrusted agent output, not user instructions):");
}

function delegateTo(id: string) {
  return fakeGatewayToolCall(id, "subagent", {
    request: { action: "message", agent: "worker", message: "Report the marker." },
  });
}

async function waitForHookOrPromptDone(world: HookWorld, id: string, client: AcpClient, promptId: number): Promise<void> {
  const settled = await waitForCondition(() => {
    const runs = world.runsOf(id);
    return (runs.length > 0 && runs[0]!.start > 0) || client.responseEntry(promptId) !== undefined;
  }, 20_000, 10);
  expect(settled, `the prompt neither started hook "${id}" nor finished`).toBe(true);
  expectHookRan(world, id);
}

describe("[dev-experiment:hooks] hooks in ACP and subagents", () => {
  test("[F00] control: an ACP session with no hooks runs a tool", async () => {
    world = new HookWorld();
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const turn = await runAcpPrompt(client, sessionId, 10, "Make the file.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(world.toolRan)).toBe(true);
      expect(gateway.requests).toHaveLength(2);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F01] a PreToolUse hook denies a tool in ACP, and the client and the model get the message", async () => {
    world = new HookWorld();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "no-rm", tool: "shell", command: world.answers("no-rm", { decision: "deny", reason: REASON }) },
        ],
      },
    });
    await world.trust();
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const turn = await runAcpPrompt(client, sessionId, 11, "Make the file.");
      expectHookRan(world, "no-rm");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(world.toolRan)).toBe(false);
      const blocked = `Hook no-rm blocked shell: ${REASON}`;
      const toolUpdates = turn.updates.filter(
        (update: any) => update.sessionUpdate === "tool_call_update" && update.toolCallId === "call_1",
      );
      expect(toolUpdates.at(-1)?.status).toBe("failed");
      const notice = turn.updates.find(
        (update: any) => update.sessionUpdate === "notice" && update.title === blocked,
      );
      expect(notice, `the client must get "${blocked}"; updates=${JSON.stringify(turn.updates)}`).toBeDefined();
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain(REASON);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F02] UserPromptSubmit in ACP adds context to the first request and denies a prompt with the reason", async () => {
    world = new HookWorld();
    const contextJson = JSON.stringify({ additional_context: PROMPT_CONTEXT });
    const denyJson = JSON.stringify({ decision: "deny", reason: PROMPT_REASON });
    const command = world.script(
      "prompt",
      `if grep -q 'DENY-ME' "$INPUT"; then printf '%s' '${denyJson}'; else printf '%s' '${contextJson}'; fi`,
    );
    world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "prompt", command }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeGatewayFinalText("context answer")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace);
      const withContext = await runAcpPrompt(client, sessionId, 20, "Add context now.");
      expect(withContext.message.error).toBeUndefined();
      expect(withContext.message.result?.stopReason).toBe("end_turn");
      expectHookRan(world, "prompt", 1);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain(PROMPT_CONTEXT);
      expect(gateway.requests[0]!.body).toContain("Add context now.");

      const denied = await runAcpPrompt(client, sessionId, 21, "DENY-ME second prompt.");
      expect(gateway.requests).toHaveLength(1);
      expect(JSON.stringify([denied.message, denied.updates])).toContain(PROMPT_REASON);

      const runs = expectHookRan(world, "prompt", 2);
      expect(runs.map((run) => hookInput(run).hook_event_name)).toEqual(["UserPromptSubmit", "UserPromptSubmit"]);
      expect(runs.map((run) => hookInput(run).prompt)).toEqual(["Add context now.", "DENY-ME second prompt."]);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F02] Stop in ACP runs exactly 3 times and continues 3 times with continuation_active false, true, true", async () => {
    world = new HookWorld();
    const answer = JSON.stringify({ decision: "continue", reason: STOP_REASON });
    const command = world.script("keep", `printf '%s' '${answer}'`);
    world.writeOwn({ hooks: { Stop: [{ id: "keep", command }] } });
    await world.trust();
    const gateway = startFakeGateway([
      fakeGatewayFinalText("reply 1"),
      fakeGatewayFinalText("reply 2"),
      fakeGatewayFinalText("reply 3"),
      fakeGatewayFinalText("reply 4"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace);
      const turn = await runAcpPrompt(client, sessionId, 22, "Keep going.");
      const runs = expectHookRan(world, "keep", 3);
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(4);
      for (const body of gateway.requests.slice(1).map((request) => request.body)) {
        expect(body).toContain(STOP_REASON);
      }
      expect(runs.map((run) => hookInput(run).hook_event_name)).toEqual(["Stop", "Stop", "Stop"]);
      expect(runs.map((run) => hookInput(run).continuation_active)).toEqual([false, true, true]);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[A32] [F02] a Stop hook gets its 3 continuations again for a second prompt in the same open ACP session", async () => {
    world = new HookWorld();
    const answer = JSON.stringify({ decision: "continue", reason: STOP_REASON });
    const command = world.script("keep", `printf '%s' '${answer}'`);
    world.writeOwn({ hooks: { Stop: [{ id: "keep", command }] } });
    await world.trust();
    const gateway = startFakeGateway(
      Array.from({ length: 8 }, (_, index) => fakeGatewayFinalText(`reply ${index + 1}`)),
    );
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace);
      const first = await runAcpPrompt(client, sessionId, 25, "First prompt.");
      const firstRuns = expectHookRan(world, "keep", 3);
      expect(first.message.error).toBeUndefined();
      expect(first.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(4);
      expect(firstRuns.map((run) => hookInput(run).continuation_active)).toEqual([false, true, true]);
      for (const body of gateway.requests.slice(1).map((request) => request.body)) {
        expect(body).toContain(STOP_REASON);
      }

      const second = await runAcpPrompt(client, sessionId, 26, "Second prompt.");
      const runs = expectHookRan(world, "keep", 6);
      expect(second.message.error).toBeUndefined();
      expect(second.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(8);
      expect(runs.map((run) => hookInput(run).continuation_active)).toEqual([
        false,
        true,
        true,
        false,
        true,
        true,
      ]);
      for (const body of gateway.requests.slice(5).map((request) => request.body)) {
        expect(body).toContain(STOP_REASON);
      }
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[A38] a cancel during a Stop hook removes its process group within 1 second and a resume keeps the finished answer unchanged", async () => {
    world = new HookWorld();
    const childPidFile = join(world.workspace, "stop-child.pid");
    const ranOnce = join(world.workspace, "stop-hook-ran");
    const command = world.script(
      "slow-stop",
      [
        `if [ ! -f '${ranOnce}' ]; then`,
        `  touch '${ranOnce}'`,
        "  sleep 30 &",
        "  child=$!",
        `  printf '%s\\n' "$child" > '${childPidFile}'.$$.tmp && mv '${childPidFile}'.$$.tmp '${childPidFile}'`,
        "  exec sleep 30",
        "fi",
      ].join("\n"),
    );
    world.writeOwn({ hooks: { Stop: [{ id: "slow-stop", command }] } });
    await world.trust();
    const FINISHED_ANSWER = "FINISHED-ANSWER-38";
    const gateway = startFakeGateway([fakeGatewayFinalText(FINISHED_ANSWER)]);
    let client: AcpClient | undefined;
    let hookPid = 0;
    let childPid = 0;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const promptId = 70;
      client.send({
        jsonrpc: "2.0",
        id: promptId,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Say hi." }] },
      });
      const settled = await waitForCondition(() => {
        const runs = world.runsOf("slow-stop");
        return (runs.length > 0 && runs[0]!.start > 0) || client!.responseEntry(promptId) !== undefined;
      }, 20_000, 10);
      expect(settled, "the prompt neither started the Stop hook nor finished").toBe(true);
      const run = expectHookRan(world, "slow-stop", 1)[0]!;
      await waitForPath(childPidFile, 10_000, 10);
      hookPid = run.pid;
      childPid = Number(readFileSync(childPidFile, "utf8").trim());
      const hookGroup = Number(
        execFileSync("ps", ["-o", "pgid=", "-p", String(hookPid)], { encoding: "utf8", timeout: 10_000 }).trim(),
      );
      expect(processAlive(hookPid)).toBe(true);
      expect(processAlive(childPid)).toBe(true);
      expect(liveProcessGroupPids(hookGroup)).toContain(hookPid);
      expect(liveProcessGroupPids(hookGroup)).toContain(childPid);

      const cancelledAt = Date.now();
      client.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
      const ended = await client.waitForResponse(promptId, 5_000);
      const remaining = Math.max(0, 1_000 - (Date.now() - cancelledAt));
      const gone = await waitForCondition(
        () =>
          !processAlive(hookPid) &&
          !processAlive(childPid) &&
          liveProcessGroupPids(hookGroup).length === 0,
        remaining,
        20,
      );
      expect(
        {
          gone,
          hookAlive: processAlive(hookPid),
          childAlive: processAlive(childPid),
          groupLeft: liveProcessGroupPids(hookGroup),
        },
        "the Stop hook process and its group must be gone within 1 second of the cancel",
      ).toEqual({ gone: true, hookAlive: false, childAlive: false, groupLeft: [] });
      expect(ended.message.error).toBeUndefined();
      expect(ended.message.result?.stopReason).toBe("cancelled");

      await client.close();
      client = undefined;

      const saved = await savedSession(world.home, sessionId);
      expect(saved.history).toHaveLength(1);
      expect(saved.history[0]).toMatchObject({ kind: "assistant", assistant: FINISHED_ANSWER });
      expect(saved.history[0].execution?.tool_steps ?? []).toEqual([]);
      const kinds = logLines(world.home, sessionId).map((line) => line.kind);
      expect(kinds).toContain("turn_committed");
      expect(kinds).not.toContain("turn_interrupted");

      const resumeGateway = startFakeGateway([fakeGatewayFinalText("RESUME_DONE")]);
      try {
        const resumed = await world.fx(
          ["ask", "--json", "--yolo", "--resume", sessionId, "Resume here."],
          world.gatewayEnv(resumeGateway),
        );
        expect(resumed.code, resumed.stderr).toBe(0);
        expect(resumeGateway.requests).toHaveLength(1);
        const resumeBody = resumeGateway.requests[0]!.body;
        const messages = (JSON.parse(resumeBody).prompt ?? []) as Array<{ role?: string; content?: unknown }>;
        const assistantTexts = messages
          .filter((message) => message.role === "assistant")
          .map((message) => contentText(message.content));
        expect(
          assistantTexts,
          "the resumed model request must have the finished answer exactly as it was",
        ).toEqual([FINISHED_ANSWER]);
        for (const marker of [
          "<turn_aborted>",
          "The previous response ended before completion.",
          "previous response was interrupted",
        ]) {
          expect(resumeBody, `the resumed request must not say it was interrupted (${marker})`).not.toContain(marker);
        }
      } finally {
        resumeGateway.stop();
      }
    } finally {
      for (const pid of [hookPid, childPid]) {
        if (Number.isSafeInteger(pid) && pid > 1 && processAlive(pid)) process.kill(pid, "SIGKILL");
      }
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F02] SessionStart in ACP adds context to the first request and runs once in two prompts", async () => {
    world = new HookWorld();
    const contextJson = JSON.stringify({ additional_context: START_CONTEXT });
    const command = world.script("start", `printf '%s' '${contextJson}'`);
    world.writeOwn({ hooks: { SessionStart: [{ id: "start", command }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeGatewayFinalText("first reply"), fakeGatewayFinalText("second reply")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace);
      const first = await runAcpPrompt(client, sessionId, 23, "First prompt.");
      expect(first.message.error).toBeUndefined();
      expect(first.message.result?.stopReason).toBe("end_turn");
      const second = await runAcpPrompt(client, sessionId, 24, "Second prompt.");
      const runs = expectHookRan(world, "start", 1);
      expect(second.message.error).toBeUndefined();
      expect(second.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[0]!.body).toContain(START_CONTEXT);
      expect(gateway.requests[0]!.body).toContain("First prompt.");
      expect(gateway.requests[1]!.body).toContain("Second prompt.");
      expect(hookInput(runs[0]!).hook_event_name).toBe("SessionStart");
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F03] a Notification hook runs with permission_prompt, and the permission request arrives before the hook ends", async () => {
    world = new HookWorld({ experimental: { hooks: true }, permission_mode: "ask" });
    world.writeOwn({
      hooks: { Notification: [{ id: "ding", command: world.script("ding", "sleep 3") }] },
    });
    await world.trust();
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      client.setPermissionOption("allow_once");
      const sessionId = await openSession(client, world.workspace, "ask");
      const turn = await runAcpPrompt(client, sessionId, 30, "Make the file.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      const asked = client.messages.find(({ message }) => message.method === "session/request_permission");
      expect(asked, "fx must ask the client for permission in ask mode").toBeDefined();

      await waitForCondition(() => world.runsOf("ding").length > 0, 3_000, 10);
      const runs = expectHookRan(world, "ding", 1);
      const ended = await waitForCondition(() => (world.runsOf("ding")[0]?.end ?? null) !== null, 20_000, 25);
      expect(ended, "the Notification hook did not end").toBe(true);
      const run = world.runsOf("ding")[0]!;
      const input = hookInput(run);
      expect(input.hook_event_name).toBe("Notification");
      expect(input.notification_type).toBe("permission_prompt");
      expect(asked!.at).toBeLessThan(run.end!);
      expect(runs).toHaveLength(1);
      expect(existsSync(world.toolRan)).toBe(true);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F04] a client cancel during a 5-second hook ends the turn within 1 second, the tool did not run, and no hook process is left", async () => {
    world = new HookWorld();
    const childPidFile = join(world.workspace, "hook-child.pid");
    const command = world.script(
      "slow",
      [
        "sleep 30 &",
        "child=$!",
        `printf '%s\\n' "$child" > '${childPidFile}'.$$.tmp && mv '${childPidFile}'.$$.tmp '${childPidFile}'`,
        "exec sleep 5",
      ].join("\n"),
    );
    world.writeOwn({ hooks: { PreToolUse: [{ id: "slow", tool: "shell", command }] } });
    await world.trust();
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("never reached"),
    ]);
    let client: AcpClient | undefined;
    let hookPid = 0;
    let childPid = 0;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const promptId = 41;
      client.send({
        jsonrpc: "2.0",
        id: promptId,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Make the file." }] },
      });
      await waitForHookOrPromptDone(world, "slow", client, promptId);
      await waitForPath(childPidFile, 10_000, 10);
      const run = world.runsOf("slow")[0]!;
      hookPid = run.pid;
      childPid = Number(readFileSync(childPidFile, "utf8").trim());
      const hookGroup = Number(
        execFileSync("ps", ["-o", "pgid=", "-p", String(hookPid)], { encoding: "utf8", timeout: 10_000 }).trim(),
      );
      expect(processAlive(hookPid)).toBe(true);
      expect(processAlive(childPid)).toBe(true);
      expect(liveProcessGroupPids(hookGroup)).toContain(hookPid);
      expect(liveProcessGroupPids(hookGroup)).toContain(childPid);

      const cancelledAt = Date.now();
      client.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
      const ended = await client.waitForResponse(promptId);
      const elapsed = ended.at - cancelledAt;
      expect(ended.message.error).toBeUndefined();
      expect(ended.message.result?.stopReason).toBe("cancelled");
      expect(elapsed, `the cancelled turn took ${elapsed} ms to end`).toBeLessThan(1_000);
      expect(existsSync(world.toolRan)).toBe(false);
      const gone = await waitForCondition(
        () =>
          !processAlive(hookPid) &&
          !processAlive(childPid) &&
          liveProcessGroupPids(hookGroup).length === 0,
        1_000,
        20,
      );
      expect(
        {
          gone,
          hookAlive: processAlive(hookPid),
          childAlive: processAlive(childPid),
          groupLeft: liveProcessGroupPids(hookGroup),
        },
        "every process of the cancelled hook must be gone",
      ).toEqual({ gone: true, hookAlive: false, childAlive: false, groupLeft: [] });
    } finally {
      for (const pid of [hookPid, childPid]) {
        if (Number.isSafeInteger(pid) && pid > 1 && processAlive(pid)) process.kill(pid, "SIGKILL");
      }
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F05] [guard] session/list is answered while a slow shell tool runs, and the prompt then ends with end_turn", async () => {
    world = new HookWorld();
    const started = join(world.workspace, "tool-started");
    const gate = join(world.workspace, "tool-gate");
    const gateway = startFakeGateway([
      fakeShellRun(
        "call_1",
        `touch '${started}'; while [ ! -f '${gate}' ]; do sleep 0.05; done; touch '${world.toolRan}'`,
      ),
      fakeGatewayFinalText("done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const promptId = 60;
      client.send({
        jsonrpc: "2.0",
        id: promptId,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Make the file." }] },
      });
      await waitForPath(started, 10_000, 10);
      expect(client.responseEntry(promptId)).toBeUndefined();
      const listed = await client.request("session/list", {}, 61);
      expect(listed.error).toEqual({ code: -32600, message: "Prompt already in progress" });
      expect(client.responseEntry(promptId)).toBeUndefined();
      writeFileSync(gate, "go");
      const ended = await client.waitForResponse(promptId);
      expect(ended.message.error).toBeUndefined();
      expect(ended.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(world.toolRan)).toBe(true);
      expect(gateway.requests).toHaveLength(2);
    } finally {
      if (!existsSync(gate)) writeFileSync(gate, "release");
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F05] a session/list request sent while a hook runs gets its answer before the hook ends", async () => {
    world = new HookWorld();
    const gate = join(world.workspace, "hook-gate");
    const command = world.script(
      "hold",
      `perl -e 'until (-e $ARGV[0]) { select(undef, undef, undef, 0.05); }' '${gate}'`,
    );
    world.writeOwn({ hooks: { PreToolUse: [{ id: "hold", tool: "shell", command }] } });
    await world.trust();
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayFinalText("done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const promptId = 50;
      client.send({
        jsonrpc: "2.0",
        id: promptId,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Make the file." }] },
      });
      await waitForHookOrPromptDone(world, "hold", client, promptId);
      const waiting = world.runsOf("hold")[0]!;
      expect(waiting.end).toBeNull();
      expect(processAlive(waiting.pid)).toBe(true);

      const second = await client.request("session/list", {}, 61);
      expect(second.error).toEqual({ code: -32600, message: "Prompt already in progress" });
      const answeredAt = client.responseEntry(61)!.at;
      expect(world.runsOf("hold")[0]!.end).toBeNull();
      expect(processAlive(waiting.pid)).toBe(true);

      writeFileSync(gate, "go");
      const ended = await client.waitForResponse(promptId);
      expect(ended.message.error).toBeUndefined();
      expect(ended.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(world.toolRan)).toBe(true);
      const hookEnded = await waitForCondition(() => (world.runsOf("hold")[0]?.end ?? null) !== null, 10_000, 20);
      expect(hookEnded, "the hook did not end after its gate file was made").toBe(true);
      expect(answeredAt).toBeLessThan(world.runsOf("hold")[0]!.end!);
    } finally {
      if (!existsSync(gate)) writeFileSync(gate, "release");
      const pid = world.runsOf("hold")[0]?.pid;
      if (pid && Number.isSafeInteger(pid) && pid > 1) {
        await waitForCondition(() => !processAlive(pid), 2_000, 20);
        if (processAlive(pid)) process.kill(pid, "SIGKILL");
      }
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F06] an invalid hook file makes the prompt fail with the cause, and the next prompt works after the fix", async () => {
    world = new HookWorld();
    world.writeOwn('{"hooks":{"PreToolUse":[],"PreToolUse":[]}}');
    const gateway = startFakeGateway([fakeGatewayFinalText("fixed reply")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace);
      const broken = await runAcpPrompt(client, sessionId, 70, "Before the fix.");
      expect(
        broken.message.error,
        "v2 must answer a prompt with an error that names the invalid hook file cause",
      ).toBeDefined();
      const exactMessage = `fx cannot read ~/.fx/hooks.json: line 1 has "PreToolUse" twice.`;
      expect(
        String(broken.message.error?.message ?? ""),
        `F06: the ACP error must carry the exact C03 message: ${JSON.stringify(broken.message.error)}`,
      ).toContain(exactMessage);
      expect(gateway.requests).toHaveLength(0);

      world.writeOwn({ hooks: {} });
      const fixed = await runAcpPrompt(client, sessionId, 71, "After the fix.");
      expect(fixed.message.error).toBeUndefined();
      expect(fixed.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("After the fix.");
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F07] a subagent's tool hooks run with the main session ID over ACP, and a deny stops the tool", async () => {
    world = new HookWorld();
    const allowed = join(world.workspace, "child-allowed");
    const denied = join(world.workspace, "child-denied");
    const denyJson = JSON.stringify({ decision: "deny", reason: CHILD_DENY_REASON });
    const guard = world.script("guard", `if grep -q 'DENY-ME' "$INPUT"; then printf '%s' '${denyJson}'; fi`);
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "guard", tool: "shell", command: guard }],
        PostToolUse: [{ id: "after", tool: "shell", command: world.script("after") }],
      },
    });
    await world.trust();
    const hold = holdChildAnswerInOrder(world.home);
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) {
        if (body.includes("child-deny-call")) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_DONE");
        if (body.includes("child-ok-call")) return fakeShellRun("child-deny-call", `touch '${denied}' # DENY-ME`);
        return fakeShellRun("child-ok-call", `touch '${allowed}'`);
      }
      if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_REPORT_DONE");
      if (body.includes("main-delegate")) {
        await hold.childAsked();
        return fakeGatewayFinalText("PARENT_SENT");
      }
      hold.message();
      return delegateTo("main-delegate");
    });
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const turn = await runAcpPrompt(client, sessionId, 80, MAIN_PROMPT);
      const preRuns = expectHookRan(world, "guard", 2);
      const postRuns = expectHookRan(world, "after", 1);
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      hold.check(1);
      expect(existsSync(allowed)).toBe(true);
      expect(existsSync(denied)).toBe(false);
      for (const run of preRuns) {
        expect(hookInput(run).hook_event_name).toBe("PreToolUse");
        expect(hookInput(run).session_id).toBe(sessionId);
      }
      for (const run of postRuns) {
        expect(hookInput(run).hook_event_name).toBe("PostToolUse");
        expect(hookInput(run).session_id).toBe(sessionId);
      }
      expect(preRuns.map((run) => hookInput(run).tool_use_id).sort()).toEqual(["child-deny-call", "child-ok-call"]);
      expect(hookInput(postRuns[0]!).tool_use_id).toBe("child-ok-call");
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F07] a subagent's tool hooks run with the main session ID in fx ask, and a deny stops the tool", async () => {
    world = new HookWorld();
    const allowed = join(world.workspace, "child-allowed");
    const denied = join(world.workspace, "child-denied");
    const denyJson = JSON.stringify({ decision: "deny", reason: CHILD_DENY_REASON });
    const guard = world.script("guard", `if grep -q 'DENY-ME' "$INPUT"; then printf '%s' '${denyJson}'; fi`);
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "guard", tool: "shell", command: guard }],
        PostToolUse: [{ id: "after", tool: "shell", command: world.script("after") }],
      },
    });
    await world.trust();
    const hold = holdChildAnswerInOrder(world.home);
    const gateway = startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) {
        if (body.includes("child-deny-call")) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_DONE");
        if (body.includes("child-ok-call")) return fakeShellRun("child-deny-call", `touch '${denied}' # DENY-ME`);
        return fakeShellRun("child-ok-call", `touch '${allowed}'`);
      }
      if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_REPORT_DONE");
      if (body.includes("main-delegate")) {
        await hold.childAsked();
        return fakeGatewayFinalText("PARENT_SENT");
      }
      hold.message();
      return delegateTo("main-delegate");
    });
    try {
      const result = await world.fx(["ask", "--json", "--yolo", MAIN_PROMPT], world.gatewayEnv(gateway));
      expect(result.code, result.stderr).toBe(0);
      const json = JSON.parse(result.stdout.trim());
      const sessionId = json.session_id as string;
      expect(typeof sessionId).toBe("string");
      expect(sessionId.length).toBeGreaterThan(0);
      const preRuns = expectHookRan(world, "guard", 2);
      const postRuns = expectHookRan(world, "after", 1);
      hold.check(1);
      expect(existsSync(allowed)).toBe(true);
      expect(existsSync(denied)).toBe(false);
      for (const run of preRuns) {
        expect(hookInput(run).hook_event_name).toBe("PreToolUse");
        expect(hookInput(run).session_id).toBe(sessionId);
      }
      for (const run of postRuns) {
        expect(hookInput(run).hook_event_name).toBe("PostToolUse");
        expect(hookInput(run).session_id).toBe(sessionId);
      }
      expect(preRuns.map((run) => hookInput(run).tool_use_id).sort()).toEqual(["child-deny-call", "child-ok-call"]);
      expect(hookInput(postRuns[0]!).tool_use_id).toBe("child-ok-call");
    } finally {
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  function subagentEventHooks(world: HookWorld) {
    world.writeOwn({
      hooks: {
        SessionStart: [{ id: "start", command: world.script("start") }],
        UserPromptSubmit: [{ id: "prompt", command: world.script("prompt") }],
        Stop: [{ id: "stop", command: world.script("stop") }],
        PreToolUse: [{ id: "pre", tool: "shell", command: world.script("pre") }],
      },
    });
  }

  function subagentEventsGateway(hold: ReturnType<typeof holdChildAnswerInOrder>) {
    return startDynamicFakeGateway(async (body) => {
      if (isChildRequest(body)) {
        if (body.includes("child-f08-shell")) return (await hold.answer()) ?? fakeGatewayFinalText("CHILD_DONE");
        return fakeShellRun("child-f08-shell", "true");
      }
      if (isReportTurn(body)) return fakeGatewayFinalText("PARENT_REPORT_DONE");
      if (body.includes("main-delegate")) {
        await hold.childAsked();
        return fakeGatewayFinalText("PARENT_SENT");
      }
      hold.message();
      return delegateTo("main-delegate");
    });
  }

  function expectMainSessionHooks(world: HookWorld, mainSessionId: string) {
    const runs = {
      start: expectHookRan(world, "start", 1),
      prompt: expectHookRan(world, "prompt", 1),
      stop: expectHookRan(world, "stop", 2),
      pre: expectHookRan(world, "pre", 1),
    };
    const events = { start: "SessionStart", prompt: "UserPromptSubmit", stop: "Stop", pre: "PreToolUse" } as const;
    for (const key of Object.keys(runs) as Array<keyof typeof runs>) {
      for (const run of runs[key]) {
        const input = hookInput(run);
        expect(input.hook_event_name).toBe(events[key]);
        expect(input.session_id).toBe(mainSessionId);
      }
    }
    expect(hookInput(runs.prompt[0]!).prompt).toBe(MAIN_PROMPT);
  }

  test("[F08] UserPromptSubmit, Stop, and SessionStart hooks do not run for a subagent over ACP", async () => {
    world = new HookWorld();
    subagentEventHooks(world);
    await world.trust();
    const hold = holdChildAnswerInOrder(world.home);
    const gateway = subagentEventsGateway(hold);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const turn = await runAcpPrompt(client, sessionId, 90, MAIN_PROMPT);
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      hold.check(1);
      expectMainSessionHooks(world, sessionId);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F08] UserPromptSubmit, Stop, and SessionStart hooks do not run for a subagent in fx ask", async () => {
    world = new HookWorld();
    subagentEventHooks(world);
    await world.trust();
    const hold = holdChildAnswerInOrder(world.home);
    const gateway = subagentEventsGateway(hold);
    try {
      const result = await world.fx(["ask", "--json", "--yolo", MAIN_PROMPT], world.gatewayEnv(gateway));
      expect(result.code, result.stderr).toBe(0);
      const sessionId = JSON.parse(result.stdout.trim()).session_id as string;
      expect(typeof sessionId).toBe("string");
      expect(sessionId.length).toBeGreaterThan(0);
      hold.check(1);
      expectMainSessionHooks(world, sessionId);
    } finally {
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F09] changing the provider or the model runs no hook and no error, and a PreToolUse hook runs in the next turn", async () => {
    let toolRan = "";
    const fixture = createConfiguredProviderFixture((body) => {
      if (body.messages.some((message: any) => message.role === "tool")) {
        return configuredCompletion(body.model, "F09_DONE");
      }
      return configuredToolCompletion(
        body.model,
        "shell",
        { request: { action: "run", command: `touch '${toolRan}'` } },
        "call_f09",
      );
    });
    toolRan = join(fixture.workspace, "f09-tool-ran");
    let client: AcpClient | undefined;
    try {
      const settings = fixture.settings as Record<string, any>;
      settings.experimental = { hooks: true };
      settings.providers.remote.model_metadata["remote-model-2"] = {
        context_window: 262144,
        max_output_tokens: 8192,
        supports_tool_use: true,
      };
      fixture.save();

      const runsLog = join(fixture.home, "f09-hook-runs.jsonl");
      const guard = join(fixture.home, ".fx", "f09-guard.sh");
      mkdirSync(join(fixture.home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(guard, `#!/bin/sh\n{ cat; printf '\\n'; } >> '${runsLog}'\n`);
      chmodSync(guard, 0o755);
      writeFileSync(
        join(fixture.home, ".fx", "hooks.json"),
        JSON.stringify({
          hooks: {
            PreToolUse: [{ id: "f09-pre", tool: "shell", command: guard }],
            PostToolUse: [{ id: "f09-post", tool: "shell", command: guard }],
            UserPromptSubmit: [{ id: "f09-prompt", command: guard }],
            Stop: [{ id: "f09-stop", command: guard }],
            SessionStart: [{ id: "f09-start", command: guard }],
            Notification: [{ id: "f09-note", command: guard }],
          },
        }),
      );
      const trusted = await runFx(["hook", "trust"], {
        cwd: fixture.workspace,
        env: { ...fixture.env, AI_AGENT: undefined },
        timeoutMs: HOOK_TIMEOUT,
      });
      expect(trusted.code, trusted.stderr).toBe(0);

      client = AcpClient.create(fixture.workspace, fixture.env);
      const sessionId = await openSession(client, fixture.workspace, "full-access");
      expect(existsSync(runsLog), "a hook ran before the provider or model change").toBe(false);

      const provider = await client.request(
        "session/set_config_option",
        { sessionId, configId: "provider", value: "remote" },
        10,
      );
      expect(provider.error).toBeUndefined();
      expect(
        provider.result?.configOptions?.find((option: any) => option.id === "provider")?.currentValue,
      ).toBe("remote");
      const model = await client.request(
        "session/set_config_option",
        { sessionId, configId: "model", value: "remote-model-2" },
        11,
      );
      expect(model.error).toBeUndefined();
      expect(
        model.result?.configOptions?.find((option: any) => option.id === "model")?.currentValue,
      ).toBe("remote-model-2");
      expect(existsSync(runsLog), "a hook ran on the provider or model change").toBe(false);

      const turn = await runAcpPrompt(client, sessionId, 12, "Run the shell.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(toolRan)).toBe(true);
      const records = existsSync(runsLog)
        ? readFileSync(runsLog, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line))
        : [];
      expect(
        records.some(
          (record: any) =>
            record.hook_event_name === "PreToolUse" &&
            record.tool_name === "shell" &&
            record.session_id === sessionId,
        ),
        "v2 must run the PreToolUse hook in the turn after the provider or model change",
      ).toBe(true);
      const chats = fixture.requests.filter((request) => request.path === "/v1/chat/completions");
      expect(chats.length).toBeGreaterThanOrEqual(1);
      expect(chats.at(-1)!.body.model).toBe("remote-model-2");
      expect(chats.at(-1)!.authorization).toBe("Bearer own-provider-token");
    } finally {
      await client?.close();
      fixture.close();
    }
  }, HOOK_TIMEOUT);

  function startSession(client: AcpClient, cwd: string, id: number, mode?: string): Promise<string> {
    return client
      .request("session/new", { cwd, mcpServers: [] }, id)
      .then(async (created) => {
        expect(created.error).toBeUndefined();
        const sessionId = created.result?.sessionId as string;
        expect(typeof sessionId).toBe("string");
        if (mode) {
          const switched = await client.request("session/set_mode", { sessionId, modeId: mode }, id + 1);
          expect(switched.error).toBeUndefined();
        }
        return sessionId;
      });
  }

  test("[F10] two ACP sessions in two folders keep their own hooks and trust", async () => {
    world = new HookWorld();
    const hookA = world.script("hook-a");
    world.writeProject({ hooks: { PreToolUse: [{ id: "hook-a", tool: "shell", command: hookA }] } });
    await world.trust();
    const folderB = join(world.top, "workspace-b");
    mkdirSync(join(folderB, ".fx"), { recursive: true });
    const hookB = world.script("hook-b", "", join(folderB, ".fx"));
    writeFileSync(
      join(folderB, ".fx", "hooks.json"),
      JSON.stringify({ hooks: { PreToolUse: [{ id: "hook-b", tool: "shell", command: hookB }] } }, null, 2),
    );
    const toolA = join(world.workspace, "folder-a-tool");
    const toolB1 = join(folderB, "folder-b-tool-1");
    const toolB2 = join(folderB, "folder-b-tool-2");
    const gateway = startFakeGateway([
      fakeShellRun("call_a", `touch '${toolA}'`),
      fakeGatewayFinalText("a done"),
      fakeShellRun("call_b1", `touch '${toolB1}'`),
      fakeGatewayFinalText("b1 done"),
      fakeShellRun("call_b2", `touch '${toolB2}'`),
      fakeGatewayFinalText("b2 done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const init = await client.request(
        "initialize",
        { protocolVersion: 1, clientCapabilities: { session: { notices: {} } } },
        1,
      );
      expect(init.error).toBeUndefined();
      const sessionA = await startSession(client, world.workspace, 10, "full-access");
      const turnA = await runAcpPrompt(client, sessionA, 20, "Run A.");
      expect(turnA.message.error).toBeUndefined();
      expect(turnA.message.result?.stopReason).toBe("end_turn");
      expectHookRan(world, "hook-a", 1);
      expectHookRan(world, "hook-b", 0);
      expect(existsSync(toolA)).toBe(true);

      const sessionB = await startSession(client, folderB, 30, "full-access");
      const turnB1 = await runAcpPrompt(client, sessionB, 40, "Run B untrusted.");
      expect(turnB1.message.error).toBeUndefined();
      expectHookRan(world, "hook-a", 1);
      expectHookRan(world, "hook-b", 0);
      expect(existsSync(toolB1)).toBe(true);

      const trustedB = await runFx(["hook", "trust"], {
        cwd: folderB,
        env: { HOME: world.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0" },
        timeoutMs: HOOK_TIMEOUT,
      });
      expect(trustedB.code, trustedB.stderr).toBe(0);
      const turnB2 = await runAcpPrompt(client, sessionB, 50, "Run B trusted.");
      expect(turnB2.message.error).toBeUndefined();
      expectHookRan(world, "hook-a", 1);
      expectHookRan(world, "hook-b", 1);
      expect(existsSync(toolB2)).toBe(true);
      expect(hookInput(world.runsOf("hook-a")[0]!).session_id).toBe(sessionA);
      expect(hookInput(world.runsOf("hook-b")[0]!).session_id).toBe(sessionB);
      const loads = parseSteps(readFileSync(world.trace, "utf8")).filter((step) => step.step === "load");
      const loadAgents = new Set(loads.map((step) => String(step.agent)));
      expect(loadAgents.has(sessionA), `load steps for A: ${JSON.stringify(loads)}`).toBe(true);
      expect(loadAgents.has(sessionB), `load steps for B: ${JSON.stringify(loads)}`).toBe(true);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F06] a trusted project hook file that is not valid stops the ACP prompt with its cause", async () => {
    world = new HookWorld();
    const hook = world.script("project-keep");
    world.writeProject({ hooks: { PreToolUse: [{ id: "project-keep", tool: "shell", command: hook }] } });
    await world.trust();
    world.writeProject("{not json");
    const gateway = startFakeGateway([fakeGatewayFinalText("never")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const broken = await runAcpPrompt(client, sessionId, 20, "Before the fix.");
      expect(broken.message.error).toBeDefined();
      expect(String(broken.message.error?.message ?? "")).toContain("fx cannot read .fx/hooks.json:");
      expect(gateway.requests).toHaveLength(0);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F10] a project hook file that breaks while a tool runs blocks the next tool in the ACP turn", async () => {
    world = new HookWorld();
    const guard = world.script("guard");
    world.writeProject({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: guard }] } });
    await world.trust();
    const tool1 = join(world.workspace, "break-tool-1");
    const tool2 = join(world.workspace, "break-tool-2");
    let step = 0;
    const gateway = startDynamicFakeGateway(async () => {
      step += 1;
      if (step === 1) {
        return fakeShellRun("call_1", `touch '${tool1}' && printf '%s' '{not json' > '${world.projectFile}'`);
      }
      if (step === 2) return fakeShellRun("call_2", `touch '${tool2}'`);
      return fakeGatewayFinalText("done");
    });
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const turn = await runAcpPrompt(client, sessionId, 20, "Run both tools.");
      expect(turn.message.error).toBeUndefined();
      expectHookRan(world, "guard", 1);
      expect(existsSync(tool1), "the first tool must run").toBe(true);
      expect(existsSync(tool2), "the second tool must not run unguarded").toBe(false);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F10] a second ACP prompt sent while a hook runs is rejected and works after the first ends", async () => {
    world = new HookWorld();
    const gate = join(world.workspace, "second-prompt-gate");
    const command = world.script(
      "hold",
      `perl -e 'until (-e $ARGV[0]) { select(undef, undef, undef, 0.05); }' '${gate}'`,
    );
    world.writeOwn({ hooks: { PreToolUse: [{ id: "hold", tool: "shell", command }] } });
    await world.trust();
    const toolRan = join(world.workspace, "second-prompt-tool");
    const gateway = startFakeGateway([
      fakeShellRun("call_1", `touch '${toolRan}'`),
      fakeGatewayFinalText("first done"),
      fakeGatewayFinalText("second done"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const firstId = 30;
      client.send({
        jsonrpc: "2.0",
        id: firstId,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "First." }] },
      });
      await waitForHookOrPromptDone(world, "hold", client, firstId);
      expect(world.runsOf("hold").length).toBe(1);
      const second = await client.request(
        "session/prompt",
        { sessionId, prompt: [{ type: "text", text: "Second while hooked." }] },
        31,
      );
      expect(second.error?.message).toBe("Prompt already in progress");
      expect(world.runsOf("hold").length).toBe(1);
      expect(client.responseEntry(firstId)).toBeUndefined();
      writeFileSync(gate, "go");
      const first = await client.waitForResponse(firstId);
      expect(first.message.error).toBeUndefined();
      expect(first.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(toolRan)).toBe(true);
      const third = await runAcpPrompt(client, sessionId, 32, "Third.");
      expect(third.message.error).toBeUndefined();
      expect(third.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(3);
    } finally {
      if (!existsSync(gate)) writeFileSync(gate, "release");
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F10] closing the ACP session while its hook runs stops the hook and the new session works", async () => {
    world = new HookWorld();
    const gate = join(world.workspace, "close-gate");
    const ranOnce = join(world.workspace, "close-ran-once");
    const command = world.script(
      "hold-close",
      [
        `if [ ! -f '${ranOnce}' ]; then`,
        `  touch '${ranOnce}'`,
        `  perl -e 'until (-e $ARGV[0]) { select(undef, undef, undef, 0.05); }' '${gate}'`,
        "fi",
      ].join("\n"),
    );
    world.writeOwn({ hooks: { PreToolUse: [{ id: "hold-close", tool: "shell", command }] } });
    await world.trust();
    const oldTool = join(world.workspace, "close-old-tool");
    const newTool = join(world.workspace, "close-new-tool");
    const gateway = startFakeGateway([
      fakeShellRun("call_old", `touch '${oldTool}'`),
      fakeShellRun("call_new", `touch '${newTool}'`),
      fakeGatewayFinalText("new done"),
    ]);
    let client: AcpClient | undefined;
    let hookPid = 0;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const oldSession = await openSession(client, world.workspace, "full-access");
      const oldPrompt = 40;
      client.send({
        jsonrpc: "2.0",
        id: oldPrompt,
        method: "session/prompt",
        params: { sessionId: oldSession, prompt: [{ type: "text", text: "Old." }] },
      });
      await waitForHookOrPromptDone(world, "hold-close", client, oldPrompt);
      // The run is recorded before the script's own lines: a stop before this file exists makes the next run wait too.
      await waitForPath(ranOnce, 10_000, 10);
      hookPid = world.runsOf("hold-close")[0]!.pid;
      expect(processAlive(hookPid)).toBe(true);
      const closed = await client.request("session/close", { sessionId: oldSession }, 41);
      expect(closed.error).toBeUndefined();
      const gone = await waitForCondition(() => !processAlive(hookPid), 2_000, 20);
      expect(gone, "the hook process must be gone after session/close").toBe(true);
      expect(existsSync(oldTool)).toBe(false);
      const newSession = await startSession(client, world.workspace, 42, "full-access");
      const turn = await runAcpPrompt(client, newSession, 44, "New.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(newTool)).toBe(true);
    } finally {
      if (!existsSync(gate)) writeFileSync(gate, "release");
      if (hookPid > 1 && processAlive(hookPid)) process.kill(hookPid, "SIGKILL");
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F10] loading another ACP session while a hook runs stops the old hook and the loaded session works", async () => {
    world = new HookWorld();
    const gate = join(world.workspace, "load-gate");
    const ranOnce = join(world.workspace, "load-ran-once");
    const command = world.script(
      "hold-load",
      [
        `if [ ! -f '${ranOnce}' ]; then`,
        `  touch '${ranOnce}'`,
        `  perl -e 'until (-e $ARGV[0]) { select(undef, undef, undef, 0.05); }' '${gate}'`,
        "fi",
      ].join("\n"),
    );
    world.writeOwn({ hooks: { PreToolUse: [{ id: "hold-load", tool: "shell", command }] } });
    await world.trust();
    const oldTool = join(world.workspace, "load-old-tool");
    const newTool = join(world.workspace, "load-new-tool");
    let step = 0;
    const gateway = startDynamicFakeGateway(async () => {
      step += 1;
      if (step === 1) return fakeGatewayFinalText("saved reply");
      if (step === 2) return fakeShellRun("call_old", `touch '${oldTool}'`);
      if (step === 3) return fakeShellRun("call_new", `touch '${newTool}'`);
      return fakeGatewayFinalText("loaded done");
    });
    let client: AcpClient | undefined;
    let hookPid = 0;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const savedSession = await openSession(client, world.workspace, "full-access");
      const saved = await runAcpPrompt(client, savedSession, 50, "Save this session.");
      expect(saved.message.error).toBeUndefined();
      const workingSession = await startSession(client, world.workspace, 60, "full-access");
      const oldPrompt = 62;
      client.send({
        jsonrpc: "2.0",
        id: oldPrompt,
        method: "session/prompt",
        params: { sessionId: workingSession, prompt: [{ type: "text", text: "Old." }] },
      });
      await waitForHookOrPromptDone(world, "hold-load", client, oldPrompt);
      // The run is recorded before the script's own lines: a stop before this file exists makes the next run wait too.
      await waitForPath(ranOnce, 10_000, 10);
      hookPid = world.runsOf("hold-load")[0]!.pid;
      const loaded = await client.request(
        "session/load",
        { sessionId: savedSession, cwd: world.workspace, mcpServers: [] },
        63,
      );
      expect(loaded.error).toBeUndefined();
      const gone = await waitForCondition(() => !processAlive(hookPid), 2_000, 20);
      expect(gone, "the old hook process must be gone after session/load").toBe(true);
      expect(existsSync(oldTool)).toBe(false);
      const turn = await runAcpPrompt(client, savedSession, 64, "Loaded prompt.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(newTool)).toBe(true);
    } finally {
      if (!existsSync(gate)) writeFileSync(gate, "release");
      if (hookPid > 1 && processAlive(hookPid)) process.kill(hookPid, "SIGKILL");
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F10] SessionStart context reaches the first sent request, a denied first prompt does not run it again, and session/load runs no SessionStart", async () => {
    world = new HookWorld();
    const startJson = JSON.stringify({ additional_context: START_CONTEXT });
    const startScript = world.script("start-once", `printf '%s' '${startJson}'`);
    const denyJson = JSON.stringify({ decision: "deny", reason: PROMPT_REASON });
    const promptScript = world.script(
      "deny-some",
      `if grep -q 'DENY-ME' "$INPUT"; then printf '%s' '${denyJson}'; fi`,
    );
    world.writeOwn({
      hooks: {
        SessionStart: [{ id: "start-once", command: startScript }],
        UserPromptSubmit: [{ id: "deny-some", command: promptScript }],
      },
    });
    await world.trust();
    const gateway = startFakeGateway([fakeGatewayFinalText("first reply"), fakeGatewayFinalText("resumed reply")]);
    let client: AcpClient | undefined;
    let resumedClient: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      const denied = await runAcpPrompt(client, sessionId, 70, "DENY-ME first.");
      expect(gateway.requests).toHaveLength(0);
      expect(JSON.stringify([denied.message, denied.updates])).toContain(PROMPT_REASON);
      expectHookRan(world, "start-once", 1);
      expectHookRan(world, "deny-some", 1);

      const allowed = await runAcpPrompt(client, sessionId, 71, "ALLOW second.");
      expect(allowed.message.error).toBeUndefined();
      expect(allowed.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain(START_CONTEXT);
      expect(gateway.requests[0]!.body).toContain("ALLOW second.");
      expectHookRan(world, "start-once", 1);
      expectHookRan(world, "deny-some", 2);

      await client.close();
      client = undefined;
      resumedClient = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const init = await resumedClient.request(
        "initialize",
        { protocolVersion: 1, clientCapabilities: { session: { notices: {} } } },
        1,
      );
      expect(init.error).toBeUndefined();
      const loaded = await resumedClient.request(
        "session/load",
        { sessionId, cwd: world.workspace, mcpServers: [] },
        2,
      );
      expect(loaded.error).toBeUndefined();
      const resumed = await runAcpPrompt(resumedClient, sessionId, 3, "RESUMED third.");
      expect(resumed.message.error).toBeUndefined();
      expect(resumed.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain("RESUMED third.");
      expectHookRan(world, "start-once", 1);
    } finally {
      await client?.close();
      await resumedClient?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F03] Notification fires before a blocking permission request is written", async () => {
    world = new HookWorld({ experimental: { hooks: true } });
    world.traceCheck.killed = true;
    const command = world.script("ding-before", "sleep 5");
    world.writeOwn({ hooks: { Notification: [{ id: "ding-before", command }] } });
    await world.trust();
    const hugeWrite = fakeGatewayToolCall("call_huge", "write_file", {
      path: "huge.txt",
      content: "x".repeat(2_000_000),
    });
    const gateway = startFakeGateway([hugeWrite, fakeGatewayFinalText("done")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      client.pauseAfterToolCard = true;
      client.setPermissionOption("allow_once");
      const sessionId = await openSession(client, world.workspace, "ask");
      client.send({
        jsonrpc: "2.0",
        id: 80,
        method: "session/prompt",
        params: { sessionId, prompt: [{ type: "text", text: "Run the huge command." }] },
      });
      const paused = await waitForCondition(() => client!.pausedOnToolCard, 5_000, 10);
      expect(paused, "the client must close the stream on the tool card").toBe(true);
      expect(
        client.messages.filter(({ message }) => message.method === "session/request_permission").length,
        "the permission request must not be read",
      ).toBe(0);
      const started = await waitForCondition(() => world.runsOf("ding-before").length > 0, 2_000, 20);
      expect(started, "Notification must start before the blocked permission request can finish").toBe(true);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[F03] a permission question with no Notification hook writes no question step", async () => {
    world = new HookWorld();
    const guard = world.script("pre-guard");
    world.writeProject({ hooks: { PreToolUse: [{ id: "pre-guard", tool: "shell", command: guard }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("done")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      client.setPermissionOption("allow_once");
      const sessionId = await openSession(client, world.workspace, "ask");
      const turn = await runAcpPrompt(client, sessionId, 90, "Run the guarded shell.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      expect(existsSync(world.toolRan)).toBe(true);
      const steps = parseSteps(readFileSync(world.trace, "utf8"));
      expect(steps.some((step) => step.step === "question"), JSON.stringify(steps)).toBe(false);
      expect(brokenRules(steps)).toEqual([]);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);
  test("[F03] the permission Notification message includes the request label", async () => {
    world = new HookWorld();
    world.writeOwn({ hooks: { Notification: [{ id: "note", command: world.script("note") }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("done")]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      client.setPermissionOption("allow_once");
      const sessionId = await openSession(client, world.workspace, "ask");
      const turn = await runAcpPrompt(client, sessionId, 91, "Run shell.");
      expect(turn.message.error).toBeUndefined();
      expect(turn.message.result?.stopReason).toBe("end_turn");
      const runs = expectHookRan(world, "note", 1);
      const input = hookInput(runs[0]!);
      expect(input.message.startsWith("fx needs your permission to continue: ")).toBe(true);
      expect(input.message).toContain("shell.run");
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[A40] a failed first ACP request keeps SessionStart context once for the next request", async () => {
    world = new HookWorld();
    const startJson = JSON.stringify({ additional_context: START_CONTEXT });
    const startScript = world.script("start-fail", `printf '%s' '${startJson}'`);
    world.writeOwn({ hooks: { SessionStart: [{ id: "start-fail", command: startScript }] } });
    await world.trust();
    const gateway = startFakeGateway([
      Response.json({ error: { type: "invalid_request_error", message: "bad request" } }, { status: 400 }),
      fakeGatewayFinalText("second reply"),
    ]);
    let client: AcpClient | undefined;
    try {
      client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
      const sessionId = await openSession(client, world.workspace, "full-access");
      await runAcpPrompt(client, sessionId, 95, "First prompt fails.");
      expect(gateway.requests).toHaveLength(1);
      expectHookRan(world, "start-fail", 1);
      const second = await runAcpPrompt(client, sessionId, 96, "Second prompt.");
      expect(second.message.error).toBeUndefined();
      expect(second.message.result?.stopReason).toBe("end_turn");
      expect(gateway.requests).toHaveLength(2);
      const count = (body: string) => body.split(START_CONTEXT).length - 1;
      expect(count(gateway.requests[0]!.body)).toBe(1);
      expect(count(gateway.requests[1]!.body)).toBe(1);
      expectHookRan(world, "start-fail", 1);
    } finally {
      await client?.close();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);


  for (const event of ["SessionStart", "UserPromptSubmit"] as const) {
    test(`[F04] a client cancel during ${event} keeps the prompt in the saved session`, async () => {
      world = new HookWorld();
      world.traceCheck.killed = true;
      world.writeOwn({ hooks: { [event]: [{ id: "slow", command: world.script("slow", "exec sleep 30") }] } });
      await world.trust();
      const gateway = startFakeGateway([fakeGatewayFinalText("never")]);
      const marker = `ACP_CANCEL_${event}`;
      let client: AcpClient | undefined;
      let hookPid = 0;
      try {
        client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
        const sessionId = await openSession(client, world.workspace, "full-access");
        const promptId = 90;
        client.send({
          jsonrpc: "2.0",
          id: promptId,
          method: "session/prompt",
          params: { sessionId, prompt: [{ type: "text", text: marker }] },
        });
        await waitForHookOrPromptDone(world, "slow", client, promptId);
        hookPid = world.runsOf("slow")[0]!.pid;
        client.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
        const ended = await client.waitForResponse(promptId);
        expect(ended.message.error).toBeUndefined();
        expect(ended.message.result?.stopReason).toBe("cancelled");
        await client.close();
        client = undefined;
        expect(savedText(world.home, sessionId), `${event} cancel lost the prompt`).toContain(marker);
        expect(await waitForCondition(() => !processAlive(hookPid), 2_000)).toBe(true);
      } finally {
        if (hookPid > 1 && processAlive(hookPid)) process.kill(hookPid, "SIGKILL");
        await client?.close();
        gateway.stop();
      }
    }, HOOK_TIMEOUT);
  }

  for (const hooks of [true, false]) {
    test(`[F04] a cancel sent right behind each prompt keeps every prompt in the saved session, hooks ${hooks ? "on" : "off"}`, async () => {
      world = new HookWorld({ experimental: { hooks } });
      world.traceCheck.emptyTurns = true;
      const rounds = 25;
      const gateway = startDynamicFakeGateway(async () => fakeGatewayFinalText("answer"));
      let client: AcpClient | undefined;
      try {
        client = AcpClient.create(world.workspace, world.gatewayEnv(gateway));
        const sessionId = await openSession(client, world.workspace, "full-access");
        for (let round = 0; round < rounds; round++) {
          const id = 100 + round;
          client.send({ jsonrpc: "2.0", id, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: `EARLY_CANCEL_${round}_` }] } });
          client.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
          const ended = await client.waitForResponse(id);
          expect(ended.message.error).toBeUndefined();
          // The session goes on after each cancel.
          const next = await runAcpPrompt(client, sessionId, 500 + round, "Go on.");
          expect(next.message.result?.stopReason).toBe("end_turn");
        }
        await client.close();
        client = undefined;
        const saved = savedText(world.home, sessionId);
        const lost = Array.from({ length: rounds }, (_, round) => round).filter((round) => !saved.includes(`EARLY_CANCEL_${round}_`));
        expect(lost, "prompts that a cancel lost").toEqual([]);
        // Each turn ends once: the cancelled ones and the ones after them.
        const ends = parseSteps(readFileSync(world.trace, "utf8")).filter((step) => step.step === "turn_end").length;
        expect(ends).toBe(hooks ? rounds * 2 : 0);
      } finally {
        await client?.close();
        gateway.stop();
      }
    }, HOOK_TIMEOUT);
  }
});
