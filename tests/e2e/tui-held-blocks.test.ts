// A code block or a table in a streamed reply shows only once the model has
// written all of it. While it is open, the thinking lane names it, such as
// "Writing code block", and nothing of it shows. When it is complete, fx
// prints it whole, so every row of it reaches the terminal's own scrollback
// while the reply streams on, also when it is taller than the window.
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome } from "../evals/eval-helpers";
import { FAKE_GATEWAY_MODEL, startDynamicFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 30_000;
const WIDTH = 80;
const HEIGHT = 24;

type Gateway = ReturnType<typeof startDynamicFakeGateway>;

const roots: string[] = [];
const gateways: Gateway[] = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) cleanupIsolatedTestHome(root);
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

  start(): void {
    this.send({ type: "text-start", id: "answer" });
  }

  text(delta: string): void {
    this.send({ type: "text-delta", id: "answer", delta });
  }

  end(): void {
    this.send({ type: "text-end", id: "answer" });
    this.send({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
    this.write("data: [DONE]\n\n");
    this.controller?.close();
  }

  private send(event: object): void {
    this.write(`data: ${JSON.stringify(event)}\n\n`);
  }

  private write(chunk: string): void {
    if (this.controller) this.controller.enqueue(this.encoder.encode(chunk));
    else this.queued.push(chunk);
  }
}

async function startReply(prompt: string) {
  const root = realpathSync(createIsolatedTestHome());
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  const reply = new HeldReply();
  let answered = false;
  const gateway = startDynamicFakeGateway(() => {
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
      AI_GATEWAY_API_KEY: "fake-held-blocks-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: "full-access",
      NO_COLOR: "1",
    },
  });
  sessions.push(session);
  await session.waitForComposer();
  await session.sendText(prompt);
  return { reply, session };
}

function countOf(text: string, part: string): number {
  return text.split(part).length - 1;
}

function expectEachOnce(terminal: string, rows: readonly string[], when: string): void {
  for (const row of rows) expect({ when, row, count: countOf(terminal, row) }).toEqual({ when, row, count: 1 });
}

/**
 * Streams `intro`, then a block line by line, then `outro`. While the block
 * streams, the lane says `lane` and no row of the block shows. Once `outro`
 * shows, before the turn ends, the scrollback holds every row once.
 */
async function streamBlock(options: {
  prompt: string;
  intro: string;
  open: string;
  lines: string[];
  close: string;
  outro: string;
  lane: string;
  rows: string[];
}): Promise<void> {
  const { reply, session } = await startReply(options.prompt);
  reply.start();
  reply.text(`${options.intro}\n\n`);
  await session.waitForText(options.intro, TIMEOUT);
  reply.text(options.open);
  for (const line of options.lines) reply.text(`${line}\n`);
  await session.waitForText(options.lane, TIMEOUT);
  const writing = await session.captureFullScrollback();
  for (const row of options.rows) expect({ row, shown: writing.includes(row) }).toEqual({ row, shown: false });

  reply.text(`${options.close}\n${options.outro}\n`);
  await session.waitForText(options.outro, TIMEOUT);
  const streaming = await session.captureFullScrollback();
  expectEachOnce(streaming, [options.intro, ...options.rows, options.outro], "while the reply streams");

  reply.end();
  await session.waitForReplyAndTurnEnd(options.outro, TIMEOUT);
  const ended = await session.captureFullScrollback();
  expectEachOnce(ended, [options.intro, ...options.rows, options.outro], "after the turn");
  expect(countOf(ended, options.lane)).toBe(0);
}

function codeLine(index: number): string {
  return `const value${String(index).padStart(3, "0")} = ${index};`;
}

function tableCell(index: number): string {
  return `row ${String(index).padStart(3, "0")}`;
}

test.skipIf(!tmuxAvailable())(
  "a code block taller than the window shows whole once it is complete, and every row reaches scrollback while the reply streams",
  async () => {
    const lines = Array.from({ length: 60 }, (_, index) => codeLine(index + 1));
    await streamBlock({
      prompt: "write the constants",
      intro: "Here are the sixty constants.",
      open: "```ts\n",
      lines,
      close: "```",
      outro: "That is the whole list.",
      lane: "Writing code block",
      rows: lines,
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a table taller than the window shows whole once it is complete, and every row reaches scrollback while the reply streams",
  async () => {
    const cells = Array.from({ length: 40 }, (_, index) => tableCell(index + 1));
    await streamBlock({
      prompt: "list the rows",
      intro: "Here are the forty rows.",
      open: "| Name | Value |\n|---|---|\n",
      lines: cells.map((cell, index) => `| ${cell} | value ${index + 1} |`),
      close: "",
      outro: "That is every row.",
      lane: "Writing table",
      rows: cells,
    });
  },
  TIMEOUT * 4,
);
