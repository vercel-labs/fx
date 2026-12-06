// A wait for subagents that the user cancels keeps the names it waited for
// (D102), so the row of a resumed session names them. fx acp and fx ask name
// them from their own subagent host, as the TUI does, so a session that one
// of them made reads, once the TUI resumes it, as one the TUI made.
import { afterEach, expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { CHILD_MARKER, createStoryRoot, type StoryRoot } from "./fixtures/story-model";
import { LineQueue } from "./line-queue";
import { logLines, savedSessionIds } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 90_000;
const PROMPT = "CANCELLED_WAIT_STORY";

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];
const processes: ChildProcess[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const child of processes.splice(0)) if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

type StoryPrompt = Array<{ role?: string; content?: unknown }>;

function storyText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (part && typeof part === "object" && (part as { type?: string }).type === "text" ? String((part as { text?: unknown }).text ?? "") : "")).join("");
}

/** How many tool results come after the user message that holds `marker`; -1 when none holds it. */
function toolResultsAfter(body: string, marker: string): number {
  const prompt = (JSON.parse(body) as { prompt?: StoryPrompt }).prompt ?? [];
  const start = prompt.findLastIndex((message) => message.role === "user" && storyText(message.content).includes(marker));
  if (start < 0) return -1;
  return JSON.stringify(prompt.slice(start + 1)).split('"type":"tool-result"').length - 1;
}

type Story = { root: StoryRoot; trace: string; env: Record<string, string | undefined>; waitsBegun(): number; persisted(): boolean };

/**
 * Main starts lander, whose work never ends in the story, then waits for every
 * subagent, and the user cancels the wait.
 */
function startStory(): Story {
  const root = createStoryRoot();
  roots.push(root);
  const trace = join(root.root, "trace.log");
  const traced = () => (existsSync(trace) ? readFileSync(trace, "utf8") : "");
  const calls = [
    () => fakeGatewayToolCall("land", "subagent", { action: "message", agent: "lander", message: `${CHILD_MARKER} Land block B.` }),
    () => fakeGatewayToolCall("wait_1", "subagent", { action: "wait" }),
  ];
  const gateway = startDynamicFakeGateway(async (body) => {
    // Lander works until the story ends.
    if (body.includes("You are the subagent")) return new Promise<Response>(() => {});
    return calls[toolResultsAfter(body, PROMPT)]?.() ?? fakeGatewayFinalText("LANDED");
  });
  gateways.push(gateway);
  const env = {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-tool-story-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
    NO_COLOR: "1",
    FX_TRACE_LOG: trace,
    FX_TRACE_SCOPES: "mailbox,interrupt",
  };
  return {
    root,
    trace,
    env,
    waitsBegun: () => traced().split("event=wait_begin").length - 1,
    persisted: () => traced().includes("event=interrupt_persisted"),
  };
}

async function until(done: () => boolean, what: string): Promise<void> {
  const end = Date.now() + TIMEOUT;
  while (!done()) {
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(50);
  }
}

function childEnv(env: Record<string, string | undefined>): Record<string, string> {
  const merged: Record<string, string | undefined> = { PATH: process.env.PATH, TERM: "xterm-256color", ...env };
  return Object.fromEntries(Object.entries(merged).filter((entry): entry is [string, string] => entry[1] !== undefined));
}

/** The rows the TUI shows for main's tool calls once it resumes the story's session. */
async function resumedRows(story: Story): Promise<string[]> {
  const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: story.root.workspace, env: story.env, width: 110, height: 60 });
  sessions.push(resumed);
  const pane = await resumed.waitForComposer(TIMEOUT);
  return pane.split("\n").map((line) => line.trimEnd()).filter((line) => /^(●|├|└) /.test(line));
}

/** What the story's session saved about the wait the user cancelled (D102). */
function cancelledWaits(story: Story): unknown[] {
  return savedSessionIds(story.root.home)
    .flatMap((id) => logLines(story.root.home, id))
    .filter((line: any) => line.kind === "item" && line.type === "cancelled_wait")
    .map((line: any) => line.data);
}

async function tuiMade(story: Story): Promise<void> {
  const session = await TmuxSession.create({ cwd: story.root.workspace, env: story.env, width: 110, height: 60 });
  sessions.push(session);
  await session.waitForComposer();
  await session.sendText(PROMPT);
  await session.waitForPane(() => story.waitsBegun() >= 1, TIMEOUT);
  await session.waitForText("Waiting for lander", TIMEOUT);
  await session.sendInterruptEscapePair(TIMEOUT);
  await session.waitForPane(() => story.persisted(), TIMEOUT);
  await session.kill();
  sessions.splice(sessions.indexOf(session), 1);
}

/** A plain ACP client of one fx acp process: it lists no sh.fx extension. */
class PlainClient {
  readonly lines: string[] = [];
  private readonly queue = new LineQueue();
  private buffer = "";
  private nextId = 1;

  constructor(readonly child: ChildProcess) {
    child.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString("utf8");
      const parts = this.buffer.split("\n");
      this.buffer = parts.pop() ?? "";
      for (const line of parts) if (line.trim()) {
        this.lines.push(line);
        this.queue.push(line);
      }
    });
  }

  static start(story: Story): PlainClient {
    const child = spawn(FX_BIN, ["acp"], { cwd: story.root.workspace, env: childEnv(story.env), stdio: ["pipe", "pipe", "pipe"] });
    processes.push(child);
    return new PlainClient(child);
  }

  send(message: object): void {
    this.child.stdin!.write(`${JSON.stringify(message)}\n`);
  }

  /** Sends a request without waiting for its answer; returns its id. */
  start(method: string, params: object): number {
    const id = this.nextId++;
    this.send({ jsonrpc: "2.0", id, method, params });
    return id;
  }

  /** The answer to request `id`. A permission request on the way is allowed once. */
  async answer(id: number): Promise<any> {
    for (;;) {
      const message = JSON.parse(await this.queue.next(TIMEOUT, () => new Error(`fx acp sent no answer to request ${id}`)));
      if (message.id === id && message.method === undefined) return message;
      if (message.method === "session/request_permission") this.send({ jsonrpc: "2.0", id: message.id, result: { outcome: { outcome: "selected", optionId: "allow_once" } } });
    }
  }

  async request(method: string, params: object): Promise<any> {
    return this.answer(this.start(method, params));
  }

  async close(): Promise<void> {
    this.child.stdin!.end();
    this.child.kill("SIGTERM");
    await new Promise<void>((resolve) => (this.child.exitCode !== null || this.child.signalCode !== null ? resolve() : this.child.once("close", () => resolve())));
  }
}

/**
 * Runs the story through fx acp with a plain client, then loads the saved
 * session in a second fx acp. Returns the session updates and answers of the
 * turn, and the updates of the load, with the session's id and times written
 * as fixed text.
 */
async function acpMade(story: Story): Promise<{ turn: string[]; replay: string[] }> {
  const client = PlainClient.start(story);
  await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const created = await client.request("session/new", { cwd: story.root.workspace, mcpServers: [] });
  const sessionId = created.result.sessionId as string;
  const from = client.lines.length;
  const prompt = client.start("session/prompt", { sessionId, prompt: [{ type: "text", text: PROMPT }] });
  await until(() => story.waitsBegun() >= 1, "the wait to begin in fx acp");
  client.send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
  const ended = await client.answer(prompt);
  expect(ended.result.stopReason).toBe("cancelled");
  await until(() => story.persisted(), "fx acp to save the cancelled turn");
  const turn = client.lines.slice(from);
  await client.close();

  const loader = PlainClient.start(story);
  await loader.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const loadFrom = loader.lines.length;
  const loaded = await loader.request("session/load", { sessionId, cwd: story.root.workspace, mcpServers: [] });
  expect(loaded.error).toBeUndefined();
  const replay = loader.lines.slice(loadFrom).filter((line) => JSON.parse(line).method === "session/update");
  await loader.close();
  return {
    turn: turn.filter((line) => !fromSessionCode(line)).map((line) => normalized(line, sessionId)),
    replay: replay.filter((line) => !fromSessionCode(line)).map((line) => normalized(line, sessionId)),
  };
}

/** An update fx acp's session code sends around a turn, at a time of its own: no turn's byte. */
function fromSessionCode(line: string): boolean {
  const kind = JSON.parse(line).params?.update?.sessionUpdate;
  return kind === "available_commands_update" || kind === "session_info_update" || kind === "usage_update";
}

/** `line` with the session's id and times written as fixed text. */
function normalized(line: string, sessionId: string): string {
  return line
    .split(sessionId).join("SESSION")
    .replace(/"(updatedAt|createdAt|timestamp)":"[^"]*"/g, '"$1":"TIME"');
}

/** What fx ask prints for the story until main waits for lander. */
async function askPrinted(story: Story): Promise<string[]> {
  const child = spawn(FX_BIN, ["ask", PROMPT], { cwd: story.root.workspace, env: childEnv(story.env), stdio: ["ignore", "pipe", "pipe"] });
  processes.push(child);
  let output = "";
  child.stdout!.on("data", (chunk: Buffer) => (output += chunk.toString("utf8")));
  child.stderr!.on("data", (chunk: Buffer) => (output += chunk.toString("utf8")));
  await until(() => story.waitsBegun() >= 1 && output.includes("waiting for"), "fx ask to print its wait");
  child.kill("SIGKILL");
  return output.split("\n").map((line) => line.trimEnd()).filter((line) => line.length > 0);
}

async function askCancelled(story: Story): Promise<void> {
  const child = spawn(FX_BIN, ["ask", PROMPT], { cwd: story.root.workspace, env: childEnv(story.env), stdio: ["ignore", "pipe", "pipe"] });
  processes.push(child);
  await until(() => story.waitsBegun() >= 1, "the wait to begin in fx ask");
  child.kill("SIGINT");
  await until(() => child.exitCode !== null || child.signalCode !== null, "fx ask to exit after SIGINT");
  await until(() => story.persisted(), "fx ask to save the cancelled turn");
}

/** The row of the wait the user cancelled. */
function waitRow(rows: string[]): string {
  const found = rows.filter((row) => /waiting for/i.test(row));
  expect(found).toHaveLength(1);
  return found[0];
}

test.skipIf(!tmuxAvailable())(
  "a wait cancelled in the TUI saves the names it waited for and shows them once resumed",
  async () => {
    const tui = startStory();
    await tuiMade(tui);
    expect(cancelledWaits(tui)).toEqual([{ call_id: "wait_1", subagents: "lander" }]);
    const rows = await resumedRows(tui);
    expect(waitRow(rows)).toBe("└ Stopped waiting for lander");
  },
  TIMEOUT * 2,
);

// fx acp's cancel ends lander's turn as well, so its wait returns with lander's
// name and saves no cancelled wait. Naming the roster from fx acp's own subagent
// host changes no byte a plain client gets, nor the rows a resumed TUI shows.
test.skipIf(!tmuxAvailable())(
  "a wait in fx acp that a plain client cancels sends the same bytes, and resumes with the same rows",
  async () => {
    const acp = startStory();
    const { turn, replay } = await acpMade(acp);
    const rows = await resumedRows(acp);
    expect(cancelledWaits(acp)).toEqual([]);
    expect(turn).toEqual(ACP_TURN);
    expect(replay).toEqual(ACP_REPLAY);
    expect(rows).toEqual(ACP_ROWS);
  },
  TIMEOUT * 2,
);

// Naming the roster from fx ask's own subagent host changes nothing fx ask prints.
test(
  "fx ask prints the same lines up to a wait for every subagent",
  async () => {
    const ask = startStory();
    const printed = await askPrinted(ask);
    expect(printed).toEqual(ASK_PRINTED);
  },
  TIMEOUT * 2,
);

// FXC-3202: fx ask does not stop a subagent wait on SIGINT, so no cancelled
// wait is saved to resume.
test.skip(
  "a wait cancelled in fx ask names its subagents once the TUI resumes the session, as one cancelled in the TUI does (FXC-3202)",
  async () => {
    const ask = startStory();
    await askCancelled(ask);
    expect(cancelledWaits(ask)).toEqual([{ call_id: "wait_1", subagents: "lander" }]);
    expect(waitRow(await resumedRows(ask))).toBe("└ Stopped waiting for lander");
  },
  TIMEOUT * 2,
);

const ACP_TURN: string[] = [
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"land\",\"name\":\"subagent\",\"title\":\"lander · [story-child] Land block B.\",\"kind\":\"other\",\"status\":\"pending\",\"rawInput\":{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"[story-child] Land block B.\"}}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"land\",\"status\":\"in_progress\"}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"land\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"ok\\\":true,\\\"result\\\":\\\"Sent to lander, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.\\\",\"}}]}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"wait_1\",\"name\":\"subagent\",\"title\":\"waited for subagents\",\"kind\":\"other\",\"status\":\"pending\",\"rawInput\":{\"action\":\"wait\"}}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"wait_1\",\"status\":\"in_progress\"}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"wait_1\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"ok\\\":true,\\\"result\\\":\\\"A subagent's turn ended without a report. Call status to see where things stand, or wait again.\\\",\\\"error_code\\\":null,\\\"subagents\\\":[\\\"lander\\\"]}\"}}]}}}",
  "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"cancelled\"}}",
];
const ACP_REPLAY: string[] = [
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":\"turn-1-0\",\"content\":{\"type\":\"text\",\"text\":\"CANCELLED_WAIT_STORY\"}}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"land\",\"name\":\"subagent\",\"title\":\"lander · [story-child] Land block B.\",\"kind\":\"other\",\"status\":\"pending\",\"rawInput\":{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"[story-child] Land block B.\"}}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"land\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"ok\\\":true,\\\"result\\\":\\\"Sent to lander, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.\\\",\"}}]}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"wait_1\",\"name\":\"subagent\",\"title\":\"waited for subagents\",\"kind\":\"other\",\"status\":\"pending\",\"rawInput\":{\"action\":\"wait\"}}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"wait_1\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"ok\\\":true,\\\"result\\\":\\\"A subagent's turn ended without a report. Call status to see where things stand, or wait again.\\\",\\\"error_code\\\":null,\\\"subagents\\\":[\\\"lander\\\"]}\"}}]}}}",
  "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"SESSION\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"turn-1-1\",\"content\":{\"type\":\"text\",\"text\":\"Cancelled\"}}}}",
];
const ACP_ROWS: string[] = [
  "● Started a subagent",
  "├ Started lander",
  "└ Waited for lander",
  "● lander was interrupted · fx stopped before it finished ✗",
];
const ASK_PRINTED: string[] = [
  "Full access enabled: fx permission checks disabled",
  "lander working · [story-child] Land block B.",
  "waiting for subagents",
];
