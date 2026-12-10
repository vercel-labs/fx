// While a reply streams, every row that no longer changes moves into the
// terminal's own scrollback, in order and once, even when the reply is taller
// than the window. A row that is still open above them, such as a tool group
// that still reads as running, would keep every row below it off the
// scrollback until the turn ends.
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const WIDTH = 80;
const HEIGHT = 24;
const ANSWER_LINES = 40;

type Gateway = ReturnType<typeof startDynamicFakeGateway>;

const roots: string[] = [];
const gateways: Gateway[] = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

/** One model reply that the test sends event by event. */
class HeldReply {
  private controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  private readonly queued: string[] = [];
  private readonly encoder = new TextEncoder();

  response(): Response {
    return new Response(
      new ReadableStream<Uint8Array>({
        start: (controller) => {
          this.controller = controller;
          for (const chunk of this.queued.splice(0)) controller.enqueue(this.encoder.encode(chunk));
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  }

  send(...events: object[]): void {
    for (const event of events) this.write(`data: ${JSON.stringify(event)}\n\n`);
  }

  end(): void {
    this.send({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
    this.write("data: [DONE]\n\n");
    this.controller?.close();
  }

  private write(chunk: string): void {
    if (this.controller) this.controller.enqueue(this.encoder.encode(chunk));
    else this.queued.push(chunk);
  }
}

/**
 * Starts fx on a fake model whose replies are `before`, in order, and then
 * `reply`, which the test sends event by event. `files` go in the workspace.
 */
async function startReply(
  prompt: string,
  options: {
    before?: Array<() => Response>;
    files?: Record<string, string>;
    env?: Record<string, string>;
    /** Answers the requests of a subagent whose task holds `marker`. */
    child?: { marker: string; response: () => Promise<Response> };
  } = {},
) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-streamed-scrollback-")));
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  for (const [name, body] of Object.entries(options.files ?? {})) writeFileSync(join(workspace, name), body);
  const reply = new HeldReply();
  const before = [...(options.before ?? [])];
  let answered = false;
  const gateway = startDynamicFakeGateway((body) => {
    if (options.child && body.includes(options.child.marker) && !body.includes("\"role\":\"assistant\"")) return options.child.response();
    const next = before.shift();
    if (next) return next();
    if (answered) return new Response("unexpected request", { status: 500 });
    answered = true;
    return reply.response();
  });
  gateways.push(gateway);
  const session = await TmuxSession.create({
    cwd: workspace,
    width: WIDTH,
    height: HEIGHT,
    minimumHistoryLines: 2000,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-streamed-scrollback-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: "full-access",
      NO_COLOR: "1",
      ...options.env,
    },
  });
  sessions.push(session);
  await session.waitForComposer();
  await session.sendText(prompt);
  return { reply, session };
}

function answerLine(index: number): string {
  return `line ${String(index).padStart(3, "0")} of the answer, which no longer changes`;
}

function countOf(text: string, part: string): number {
  return text.split(part).length - 1;
}

/**
 * Sends the answer one line at a time. After each line shows on the screen,
 * the terminal's scrollback and screen together hold `rowsAbove` and every
 * earlier answer line exactly once.
 */
async function streamAnswerIntoScrollback(
  reply: HeldReply,
  session: TmuxSession,
  rowsAbove: string[],
): Promise<void> {
  reply.send({ type: "text-start", id: "answer" });
  for (let index = 1; index <= ANSWER_LINES; index++) {
    reply.send({ type: "text-delta", id: "answer", delta: `- ${answerLine(index)}\n` });
    await session.waitForText(answerLine(index), TIMEOUT);
    const terminal = await session.captureFullScrollback();
    for (const row of rowsAbove) {
      expect({ line: index, row, count: countOf(terminal, row) }).toEqual({ line: index, row, count: 1 });
    }
    for (let earlier = 1; earlier < index; earlier++) {
      const row = answerLine(earlier);
      expect({ line: index, row, count: countOf(terminal, row) }).toEqual({ line: index, row, count: 1 });
    }
  }
  reply.send({ type: "text-end", id: "answer" });
}

async function endReply(reply: HeldReply, session: TmuxSession): Promise<string> {
  reply.end();
  await session.waitForReplyAndTurnEnd(answerLine(ANSWER_LINES), TIMEOUT);
  const terminal = await session.captureFullScrollback();
  for (let index = 1; index <= ANSWER_LINES; index++) {
    expect({ row: answerLine(index), count: countOf(terminal, answerLine(index)) }).toEqual({ row: answerLine(index), count: 1 });
  }
  return terminal;
}

const SEARCH_QUERIES = [
  "syspolicyd first run scan latency",
  "POSIX_SPAWN_START_SUSPENDED syspolicyd",
  "MAP_JIT allow-jit execute native arm64",
];

test.skipIf(!tmuxAvailable())(
  "an answer after a provider's searches moves into scrollback while it streams, under a group that says it searched",
  async () => {
    const { reply, session } = await startReply("is there any way to nuke that cold start");
    reply.send(
      { type: "text-start", id: "intro" },
      { type: "text-delta", id: "intro", delta: "Checking whether the first-run scans can be skipped.\n" },
      { type: "text-end", id: "intro" },
    );
    SEARCH_QUERIES.forEach((query, index) => {
      const id = `search_${index}`;
      reply.send(
        { type: "tool-input-start", id, toolName: "exa_search", providerExecuted: true },
        { type: "tool-input-delta", id, delta: JSON.stringify({ query }) },
        { type: "tool-input-end", id },
        { type: "tool-call", toolCallId: id, toolName: "exa_search", input: { query }, providerExecuted: true },
        {
          type: "tool-result",
          toolCallId: id,
          toolName: "exa_search",
          result: { results: [{ title: "Notes", url: "https://example.com/notes" }] },
          providerExecuted: true,
        },
      );
    });
    await session.waitForText(SEARCH_QUERIES[SEARCH_QUERIES.length - 1], TIMEOUT);

    await streamAnswerIntoScrollback(reply, session, [
      "Checking whether the first-run scans can be skipped.",
      "● Searched the web · 3 queries",
      ...SEARCH_QUERIES,
    ]);
    const terminal = await endReply(reply, session);
    expect(countOf(terminal, "Searching")).toBe(0);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer after a tool call that came with no text moves into scrollback while it streams",
  async () => {
    const { reply, session } = await startReply("read the notes and explain them", {
      files: { "notes.md": "notes\n" },
      before: [() => fakeGatewayToolCall("read_notes", "read_file", { path: "notes.md" })],
    });
    await streamAnswerIntoScrollback(reply, session, ["notes.md"]);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer after the model's reasoning moves into scrollback while it streams",
  async () => {
    const { reply, session } = await startReply("think and answer");
    reply.send(
      { type: "reasoning-start", id: "think" },
      { type: "reasoning-delta", id: "think", delta: "Let me think about the cold start.\n" },
      { type: "reasoning-end", id: "think" },
    );
    await streamAnswerIntoScrollback(reply, session, []);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer after an approved command moves into scrollback while it streams",
  async () => {
    const { reply, session } = await startReply("run it", {
      before: [() => fakeGatewayToolCall("run_echo", "shell", { action: "run", command: "echo approved-run" })],
      env: { FX_PERMISSION_MODE: "ask" },
    });
    await session.waitForText("Permission needed", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("Ran echo approved-run", TIMEOUT);
    await streamAnswerIntoScrollback(reply, session, ["Ran echo approved-run"]);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer after an answered question moves into scrollback while it streams",
  async () => {
    const { reply, session } = await startReply("ask me first", {
      before: [() => fakeGatewayToolCall("question_1", "ask_user_question", {
        questions: [{
          question: "Which part first?",
          options: [
            { label: "Cold start", description: "Start there." },
            { label: "Warm start", description: "Then this." },
          ],
        }],
      })],
    });
    await session.waitForText("Which part first?", TIMEOUT);
    await session.sendKeys("Enter");
    await streamAnswerIntoScrollback(reply, session, ["Which part first?"]);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer resent after its first reply was cut moves into scrollback while it streams",
  async () => {
    // The first reply ends without a finish, as a dropped connection does.
    const cut = () => new Response(
      [
        { type: "text-start", id: "first" },
        { type: "text-delta", id: "first", delta: "First try line one.\nFirst try line two.\n" },
      ].map((event) => `data: ${JSON.stringify(event)}\n\n`).join(""),
      { headers: { "content-type": "text/event-stream" } },
    );
    const { reply, session } = await startReply("answer please", { before: [cut] });
    await streamAnswerIntoScrollback(reply, session, []);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer moves into scrollback while a subagent it started still works",
  async () => {
    // The child's reply never comes, so the subagent works for the whole
    // test; the gateway's stop ends the held request.
    const child = () => new Promise<Response>(() => {});
    const { reply, session } = await startReply("ask the reviewer and explain", {
      before: [
        () => fakeGatewayToolCall("ask_reviewer", "subagent", { action: "message", agent: "reviewer", message: "[child] Review the change." }),
      ],
      child: { marker: "[child]", response: child },
    });
    await streamAnswerIntoScrollback(reply, session, []);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an answer in the reply after a read that came with text moves into scrollback while it streams",
  async () => {
    const readWithText = () => fakeGatewaySse([
      { type: "text-start", id: "intro" },
      { type: "text-delta", id: "intro", delta: "I will read the notes first.\n" },
      { type: "text-end", id: "intro" },
      { type: "tool-call", toolCallId: "read_notes", toolName: "read_file", input: { path: "notes.md" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
    const { reply, session } = await startReply("read the notes and explain them", {
      files: { "notes.md": "notes\n" },
      before: [readWithText],
    });
    await streamAnswerIntoScrollback(reply, session, ["I will read the notes first.", "notes.md"]);
    await endReply(reply, session);
  },
  TIMEOUT * 4,
);
