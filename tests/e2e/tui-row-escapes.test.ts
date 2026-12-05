// A tool row that names argument text keeps the terminal safe: a model's
// streamed read_file whose path holds an escape sequence never reaches the
// terminal as one, while its arguments stream in, after its whole call
// arrives, and when the call fails. The pin is the bytes fx writes to the
// terminal, as tmux's pipe-pane logs them, so the TUI's drawing must stay
// this safe whatever text core hands it.
import { afterEach, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { createStoryRoot, type StoryRoot } from "./fixtures/story-model";
import { FAKE_GATEWAY_MODEL, startDynamicFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";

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
      "├ Couldn't read a]2;FXPWNEDb.txt",
      "└ Couldn't read cFXREDd.txt · Path not found: c\\x1b[31mFXRED\\x1b[0md.txt",
    ]);
    // Each form in which fx drew each path, as it draws them today: the
    // streaming row writes the control bytes as visible text, and the failed
    // call's row drops them and its reason writes them as visible text.
    expect(drawnPaths(bytes, "FXPWNED")).toEqual([
      "a\\u001b]2;FXPWNED\\u0007b.txt",
      "a]2;FXPWNEDb.txt",
    ]);
    expect(drawnPaths(bytes, "FXRED")).toEqual([
      "cFXREDd.txt",
      "c\\u001b[31mFXRED\\u001b[0md.txt",
      "c\\x1b[31mFXRED\\x1b[0md.txt",
    ]);
  },
  TIMEOUT,
);
