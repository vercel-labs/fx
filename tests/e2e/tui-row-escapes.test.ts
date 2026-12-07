// A tool row that names argument text keeps the terminal safe: a model's
// streamed read_file whose path holds an escape sequence never reaches the
// terminal as one, while its arguments stream in, after its whole call
// arrives, and when the call fails. The pin is the bytes fx writes to the
// terminal, as tmux's pipe-pane logs them, so the TUI's drawing must stay
// this safe whatever text core hands it.
import { afterEach, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { waitForCondition } from "./fixtures/shared-helpers";
import { createStoryRoot, type StoryRoot } from "./fixtures/story-model";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewayToolCall, startDynamicFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 90_000;
const PROMPT = "Read the two files.";
const DONE = "Both files are missing.";
// A window title set, and a red color, each from the model's arguments.
const TITLE_PATH = "a\u001b]2;FXPWNED\u0007b.txt";
const COLOR_PATH = "c\u001b[31mFXRED\u001b[0md.txt";

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

/** A reply whose events before the pause stream at once, then the rest 1.5 s later, so the
 * streaming row stays on screen with the whole call's label. */
function pausedSse(first: object[], rest: object[]): Response {
  const encoder = new TextEncoder();
  const line = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
  return new Response(new ReadableStream({
    async start(controller) {
      for (const event of first) controller.enqueue(line(event));
      await new Promise((resolve) => setTimeout(resolve, 1500));
      for (const event of rest) controller.enqueue(line(event));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { headers: { "content-type": "text/event-stream" } });
}

/** A streamed read of `path`: its arguments stream in, then the whole call, then the pause. */
function streamedRead(id: string, path: string): Response {
  return pausedSse([
    { type: "tool-input-start", id, toolName: "read_file" },
    { type: "tool-input-delta", id, delta: JSON.stringify({ path }) },
    { type: "tool-call", toolCallId: id, toolName: "read_file", input: { path } },
  ], [{ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }]);
}

/** Each form in which fx drew the path that holds `marker`, once each, sorted: the text
 * around the marker up to a space or an escape byte, after the cursor or color sequence that
 * starts it. A form that only ends another is a redraw of a row's end, whose start depends on
 * the frames fx drew, so it is left out. */
function drawnPaths(bytes: string, marker: string): string[] {
  const forms = new Set<string>();
  for (const piece of bytes.split("\u001b")) {
    const text = piece.replace(/^\[[0-9;?]*[ -/]*[@-~]/, "");
    for (const match of text.matchAll(new RegExp(`[^ ]*${marker}[^ ]*`, "g"))) forms.add(match[0]);
  }
  return [...forms].filter((form) => ![...forms].some((other) => other !== form && other.endsWith(form))).sort();
}

test.skipIf(!tmuxAvailable())(
  "a row that names argument text with escape sequences writes none of them to the terminal",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const usage = { inputTokens: { total: 900, noCache: 900, cacheRead: 0, cacheWrite: 0 }, outputTokens: { total: 12, text: 12, reasoning: 0 } };
    const replies: Array<() => Response> = [
      () => streamedRead("title_read", TITLE_PATH),
      () => streamedRead("color_read", COLOR_PATH),
      () => new Response(`data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: DONE })}\n\ndata: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage })}\n\ndata: [DONE]\n\n`, { headers: { "content-type": "text/event-stream" } }),
    ];
    const gateway = await startDynamicFakeGateway(async () => replies.shift()?.() ?? new Response("unexpected request", { status: 500 }), {
      models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }],
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-row-escapes-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "full-access",
        NO_COLOR: "1",
      },
      width: 110,
      height: 40,
    });
    sessions.push(session);
    const log = join(root.root, "pty.log");
    execFileSync("tmux", (session as any).tmuxArgs(["pipe-pane", "-o", "-t", session.name, `cat >> '${log}'`]), { stdio: "pipe" });
    await session.waitForComposer();
    await session.sendText(PROMPT);
    await session.waitForReplyAndTurnEnd(DONE, TIMEOUT);
    const pane = await session.waitForComposer(TIMEOUT);
    const title = await session.paneTitle();
    await session.kill();
    expect(existsSync(log)).toBe(true);
    const bytes = readFileSync(log).toString("utf8");

    // No escape sequence from the arguments reaches the terminal as one.
    expect(bytes).not.toContain("\u001b]2;FXPWNED");
    expect(bytes).not.toContain("FXPWNED\u0007");
    expect(bytes).not.toContain("\u001b[31mFXRED");
    expect(title).toBe(PROMPT);
    // The rows the turn ends with.
    const rows = pane.split("\n").map((line) => line.trimEnd()).filter((line) => line.includes("FXPWNED") || line.includes("FXRED"));
    expect(rows).toEqual([
      "├ Couldn't read a\\x1b]2;FXPWNED\\x07b.txt",
      "└ Couldn't read c\\x1b[31mFXRED\\x1b[0md.txt · Path not found: c\\x1b[31mFXRED\\x1b[0md.txt",
    ]);
    // Each form in which fx drew each path: the streaming row writes the
    // control bytes as JSON escapes, and the failed call's row and its reason
    // write them as visible text.
    expect(drawnPaths(bytes, "FXPWNED")).toEqual([
      "a\\u001b]2;FXPWNED\\u0007b.txt",
      "a\\x1b]2;FXPWNED\\x07b.txt",
    ]);
    expect(drawnPaths(bytes, "FXRED")).toEqual([
      "c\\u001b[31mFXRED\\u001b[0md.txt",
      "c\\x1b[31mFXRED\\x1b[0md.txt",
    ]);
  },
  TIMEOUT,
);

/** A streamed read of `path` whose arguments stream in, then wait for `gate`, before the whole
 * call arrives, so the row stays the streaming row until the test lets it go. */
function gatedRead(id: string, path: string, gate: Promise<void>): Response {
  const encoder = new TextEncoder();
  const line = (event: object) => encoder.encode(`data: ${JSON.stringify(event)}\n\n`);
  return new Response(new ReadableStream({
    async start(controller) {
      controller.enqueue(line({ type: "tool-input-start", id, toolName: "read_file" }));
      controller.enqueue(line({ type: "tool-input-delta", id, delta: JSON.stringify({ path }) }));
      await gate;
      controller.enqueue(line({ type: "tool-call", toolCallId: id, toolName: "read_file", input: { path } }));
      controller.enqueue(line({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { headers: { "content-type": "text/event-stream" } });
}

/** Each piece of `bytes` between two cursor moves that holds `needle`, once each, in order. */
function drawnPieces(bytes: string, needle: string): string[] {
  return [...new Set(bytes.split(/\u001b\[\d+;\d+H/).filter((piece) => piece.includes(needle)))];
}

/** The progress texts and end rows that FX_TEST_TUI_ROWS wrote for `call`, once each, in order. */
function recordedRows(path: string, call: string): string[] {
  const rows = readFileSync(path, "utf8").split("\n").filter((line) => line.trim()).map((line) => JSON.parse(line));
  const texts = rows
    .filter((row) => row.call === call && row.source === undefined)
    .map((row) => (row.end === undefined ? `progress ${row.progress}` : `end ${row.end} ${row.row}`));
  return [...new Set(texts)];
}

// The streaming row of a call whose arguments still stream in, with its
// styles: the text the TUI's drawing takes for it (FX_TEST_TUI_ROWS) and the
// bytes fx writes to the terminal for it, as tmux's pipe-pane logs them,
// while the call waits for the rest of its stream (plan row L18g-7).
test.skipIf(!tmuxAvailable())(
  "a streaming row keeps the bytes of its label and its target while its call's arguments stream in",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "notes.md"), "one line\n");
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    const finished = "The notes are read.";
    const replies: Array<() => Response> = [() => gatedRead("pin_read", "notes.md", gate), () => fakeGatewayFinalText(finished)];
    const gateway = await startDynamicFakeGateway(async () => replies.shift()?.() ?? new Response("unexpected request", { status: 500 }), {
      models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }],
    });
    gateways.push(gateway);
    const rows = join(root.root, "rows.jsonl");
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-row-escapes-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "full-access",
        FX_TEST_TUI_ROWS: rows,
        NO_COLOR: undefined,
      },
      width: 110,
      height: 40,
    });
    sessions.push(session);
    const log = join(root.root, "pty.log");
    execFileSync("tmux", (session as any).tmuxArgs(["pipe-pane", "-o", "-t", session.name, `cat >> '${log}'`]), { stdio: "pipe" });
    await session.waitForComposer();
    await session.sendText("Read the notes.");
    await session.waitForText("Reading notes.md", TIMEOUT);
    // The pipe copies the pane's output to the log on its own time.
    expect(await waitForCondition(() => existsSync(log) && readFileSync(log, "utf8").includes("Reading notes.md"), TIMEOUT)).toBe(true);
    const streaming = readFileSync(log, "utf8");
    const rowsWhileStreaming = recordedRows(rows, "pin_read");
    release();
    await session.waitForReplyAndTurnEnd(finished, TIMEOUT);
    await session.kill();

    expect(rowsWhileStreaming).toEqual([
      "progress ● Reading\u001b[0m",
      "progress ● Reading\u001b[0m \u001b[38;5;245mnotes.md\u001b[0m",
    ]);
    expect(drawnPieces(streaming, "notes.md")).toEqual([
      "\u001b[0m\u001b[38;5;255m●\u001b[0m \u001b[0m\u001b[38;5;245mReading notes.md",
    ]);
    expect(recordedRows(rows, "pin_read")).toEqual([
      "progress ● Reading\u001b[0m",
      "progress ● Reading\u001b[0m \u001b[38;5;245mnotes.md\u001b[0m",
      "end completed ● Read\u001b[0m \u001b[38;5;245mnotes.md\u001b[0m",
    ]);
  },
  TIMEOUT,
);

// A path outside the project through a folder link resolves to the folder's
// real name, which can hold a byte that is not UTF-8. The TUI draws the edit
// and the new file there as it always has: their rows, the turn's count of
// changed files, and each file name's link to the file core resolved, whose
// bytes the link writes as %FF (R-S14c2-draw X180).
test.skipIf(!tmuxAvailable())(
  "an edit and a new file in a folder whose real name is not UTF-8 draw their rows and links",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const outside = join(root.root, "outside");
    const real = Buffer.concat([Buffer.from(join(outside, "d")), Buffer.from([0xff]), Buffer.from("r")]);
    mkdirSync(real, { recursive: true });
    writeFileSync(Buffer.concat([real, Buffer.from("/x.txt")]), "old\n");
    symlinkSync(real, join(outside, "away"));
    writeFileSync(join(root.workspace, "plain.txt"), "old\n");
    const finished = "The three files are written.";
    const replies = [
      fakeGatewayToolCall("plain_edit", "edit_file", { path: "plain.txt", old_string: "old", new_string: "new" }),
      fakeGatewayToolCall("outside_edit", "edit_file", { path: join(outside, "away", "x.txt"), old_string: "old", new_string: "new" }),
      fakeGatewayToolCall("outside_write", "write_file", { path: join(outside, "away", "new.txt"), content: "" }),
      fakeGatewayFinalText(finished),
    ];
    const gateway = await startDynamicFakeGateway(async () => replies.shift() ?? new Response("unexpected request", { status: 500 }));
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-row-escapes-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "full-access",
        NO_COLOR: "1",
      },
      width: 110,
      height: 40,
    });
    sessions.push(session);
    const log = join(root.root, "pty.log");
    execFileSync("tmux", (session as any).tmuxArgs(["pipe-pane", "-o", "-t", session.name, `cat >> '${log}'`]), { stdio: "pipe" });
    await session.waitForComposer();
    await session.sendText("Write the three files.");
    await session.waitForReplyAndTurnEnd(finished, TIMEOUT);
    const pane = await session.waitForComposer(TIMEOUT);
    await session.kill();
    expect(existsSync(log)).toBe(true);
    const bytes = readFileSync(log).toString("latin1");

    const lines = pane.split("\n").map((line) => line.trimEnd());
    const start = lines.findIndex((line) => line.startsWith("● Edited"));
    expect(lines.slice(start, start + 4)).toEqual([
      "● Edited files",
      "├ Edited plain.txt +1/-1",
      "├ Edited x.txt +1/-1",
      "└ Wrote new.txt",
    ]);
    expect(lines.some((line) => line.includes("3 files changed +2 -2"))).toBe(true);
    expect(pane).not.toContain("not reported");
    // Each file name's link, once each, in the order fx first drew it.
    const links = [...new Set([...bytes.matchAll(/\u001b\]8;;(file:\/\/[^\u001b]*)\u001b\\/g)].map((match) => match[1].replaceAll(root.root, "<root>")))];
    expect(links).toEqual([
      "file://<root>/workspace/plain.txt",
      "file://<root>/outside/d%FFr/x.txt",
      "file://<root>/outside/d%FFr/new.txt",
    ]);
  },
  TIMEOUT,
);
