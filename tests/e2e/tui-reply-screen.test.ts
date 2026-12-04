// The TUI's screen for a reply's text, pinned as text: every kind of block a
// reply can hold, streamed in chunks that split words and block markers, at
// two widths and across a resize, and the places where the TUI's text meets
// something else: a tool call after text with no final newline, a steer that
// cuts a reply short, a reply that is restarted, a saved reply ("Done."),
// and the same turns after a resume; and a reply that carries escape bytes. The TUI is moving from the text its
// engine renders to text it renders itself from the protocol messages
// (`docs/fx-architect-build/slices.md` S14c), and these screens must not
// change on the way. Run with UPDATE_TUI_REPLY_SCREEN=1 to write the goldens.
import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { createStoryRoot, sh, storyReply, type StoryRoot } from "./fixtures/story-model";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 90_000;
const GOLDEN_DIR = join(import.meta.dir, "fixtures", "tui-reply-screen");
const UPDATE = process.env.UPDATE_TUI_REPLY_SCREEN === "1";

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

/** A reply with every kind of block the TUI draws. */
const MARKDOWN_REPLY = [
  "# Build report",
  "",
  "The desktop build **passes** now, and the _window_ opens with `createWindow({ url })`.",
  "See the [release notes](https://example.com/notes) for the rest.[^1]",
  "",
  "## What changed",
  "",
  "- One call takes an options object.",
  "- The old three-argument form is gone:",
  "  - `width` and `height` moved into the object.",
  "1. Run `sh build.sh`.",
  "2. Open the window.",
  "",
  "> The window keeps its size between runs.",
  "",
  "| File | Change | Lines |",
  "| --- | --- | ---: |",
  "| desktop/src/main.ts | one call | 1 |",
  "| desktop/src/window.ts | new options type with a longer description | 12 |",
  "",
  "```ts",
  "const win = createWindow({ url, width: 1280, height: 800 });",
  "win.show();",
  "```",
  "",
  "    indented code stays as it is",
  "",
  "---",
  "",
  "[^1]: The notes list every change.",
  "",
  "PIN_REPLY_DONE",
].join("\n");

/** The reply as stream events, cut every few bytes so chunks split words and markers. */
function chunkedReply(text: string, size = 7): object[] {
  const events: object[] = [];
  for (let at = 0; at < text.length; at += size) {
    events.push({ type: "text-delta", id: "reply_text", delta: text.slice(at, at + size) });
  }
  events.push({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
  return events;
}

function sse(events: object[]): Response {
  return new Response(events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n", {
    headers: { "content-type": "text/event-stream" },
  });
}

/** A stream that sends its text and then breaks off with no finish. */
function partialEof(text: string): Response {
  return new Response(`data: ${JSON.stringify({ type: "text-delta", id: "partial_text", delta: text })}\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

/** A stream that sends its text and then waits, until the client goes or `release` runs. */
function heldStream(text: string): { response: Response; release(): void } {
  let close = () => {};
  const response = new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(`data: ${JSON.stringify({ type: "text-delta", id: "held_text", delta: text })}\n\n`));
      close = () => {
        try {
          controller.close();
        } catch {}
      };
    },
  }), { headers: { "content-type": "text/event-stream" } });
  return { response, release: () => close() };
}

/** The text of the last user message in a request, and the tool results after it. */
function lastUserTurn(body: string): { text: string; toolResults: number } {
  const request = JSON.parse(body) as { prompt?: Array<{ role: string; content: unknown }> };
  const prompt = request.prompt ?? [];
  let last = -1;
  for (let index = 0; index < prompt.length; index += 1) if (prompt[index]!.role === "user") last = index;
  if (last < 0) return { text: "", toolResults: 0 };
  const content = prompt[last]!.content;
  const text = Array.isArray(content)
    ? content.map((part) => (part && typeof part === "object" && "text" in part ? String((part as { text: unknown }).text) : "")).join("\n")
    : String(content ?? "");
  const toolResults = JSON.stringify(prompt.slice(last + 1)).split('"type":"tool-result"').length - 1;
  return { text, toolResults };
}

function pinEnv(root: StoryRoot, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-reply-screen-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
}

/**
 * A screen with what changes from run to run, or with other changes to fx, taken out: times,
 * token counts, the version, the system prompt's size, whether skills finished loading, the
 * footer's passing message, and the test's folder. The same rules as `tui-turn-screen.test.ts`.
 */
function normalizeScreen(screen: string, root: string): string {
  return screen
    .split("\n")
    .map((line) => line.trimEnd())
    .join("\n")
    .replaceAll(root, "<root>")
    .replace(/\bv\d+\.\d+\.\d+\b/g, "vX.Y.Z")
    .replace(/system prompt: (\w+) · \d+ bytes/g, "system prompt: $1 · N bytes")
    .replace(/skills: [\w ]+$/gm, "skills: ...")
    .replace(/^(full access · \S+) {2,}\S.*$/gm, "$1")
    .replace(/\b\d+(?:\.\d+)? s\b/g, "N s")
    .replace(/\b\d{2}:\d{2}:\d{2}\b/g, "HH:MM:SS")
    .replace(/\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{1,2} (?=HH:MM:SS)/g, "")
    .replace(/\b(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?(?:ms|s)\b/g, "Ns")
    .replace(/([↑↓]) ?[\d.,]+[kM]?/g, "$1N")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function expectGolden(name: string, screen: string) {
  const path = join(GOLDEN_DIR, `${name}.txt`);
  if (UPDATE) {
    mkdirSync(GOLDEN_DIR, { recursive: true });
    writeFileSync(path, `${screen}\n`);
    return;
  }
  expect(existsSync(path)).toBe(true);
  expect(screen).toBe(readFileSync(path, "utf8").replace(/\n$/, ""));
}

/** The full transcript (Ctrl+O), every page of it from the top, then back to the composer. */
async function fullTranscript(session: TmuxSession): Promise<string> {
  await session.sendKeys("C-o");
  await session.waitForText("esc close", TIMEOUT);
  await session.sendKeys("Home");
  await Bun.sleep(300);
  const pages: string[] = [];
  let previous = "";
  for (let page = 0; page < 20; page += 1) {
    const pane = await session.capturePane();
    if (pane === previous) break;
    pages.push(pane);
    previous = pane;
    await session.sendKeys("NPage");
    await Bun.sleep(200);
  }
  await session.sendKeys("C-o");
  await session.waitForComposer(TIMEOUT);
  return pages.join("\n");
}

/** The screen once a resize settles: the grid stops changing and the composer is back. */
async function afterResize(session: TmuxSession, width: number, height: number): Promise<string> {
  await session.resizeWindow(width, height);
  return session.waitForStableComposer(TIMEOUT);
}

function markdownGateway() {
  return startDynamicFakeGateway(() => sse(chunkedReply(MARKDOWN_REPLY)));
}

test.skipIf(!tmuxAvailable())(
  "the TUI draws a reply with every kind of block the same way at width 120 and across a resize",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const gateway = markdownGateway();
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 120, height: 80 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("PIN_REPLY write the build report");
    const screen = await session.waitForReplyAndTurnEnd("PIN_REPLY_DONE", TIMEOUT);

    expectGolden("reply-120", normalizeScreen(screen, root.root));
    expectGolden("reply-120-full-transcript", normalizeScreen(await fullTranscript(session), root.root));
    expectGolden("reply-120-to-60", normalizeScreen(await afterResize(session, 60, 80), root.root));
    expectGolden("reply-60-to-120", normalizeScreen(await afterResize(session, 120, 80), root.root));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "the TUI draws a reply with every kind of block the same way at width 60",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const gateway = markdownGateway();
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 60, height: 100 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("PIN_REPLY write the build report");
    const screen = await session.waitForReplyAndTurnEnd("PIN_REPLY_DONE", TIMEOUT);

    expectGolden("reply-60", normalizeScreen(screen, root.root));
  },
  TIMEOUT * 2,
);

// A reply that carries escape bytes: a color, a cursor move, a window title
// and a bare control byte. The protocol's text has ANSI taken out, while the
// engine's renderer reads the raw reply, so the screen is pinned before the
// TUI reads the protocol's text.
const ESCAPE_REPLY = [
  "Plain words, then \u001b[31mred words\u001b[0m and a \u001b[2Kcleared line.",
  "A title \u001b]0;PIN_TITLE\u0007 sequence and a bell \u0007 byte.",
  "A cursor move \u001b[5A up, and a tab\tbetween words.",
  "",
  "PIN_ESCAPE_DONE",
].join("\n");

test.skipIf(!tmuxAvailable())(
  "the TUI draws a reply that carries escape bytes the same way",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const gateway = startDynamicFakeGateway(() => sse(chunkedReply(ESCAPE_REPLY, 5)));
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 40 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("PIN_ESCAPE write the reply");
    const screen = await session.waitForReplyAndTurnEnd("PIN_ESCAPE_DONE", TIMEOUT);

    expectGolden("escape-bytes", normalizeScreen(screen, root.root));
  },
  TIMEOUT * 2,
);

const GAP_PROMPT = "PIN_GAP check the build";
const STEER_PROMPT = "PIN_STEER write the long answer";
const STEER_TEXT = "PIN_STEER_NOW keep it to one line";
const RESTART_PROMPT = "PIN_RESTART answer once";
const SAVED_PROMPT = "PIN_SAVED run the build quietly";

/** Which of the test's prompts a request answers: the one the body names last. */
function boundaryPrompt(body: string): string | undefined {
  let found: string | undefined;
  let at = -1;
  for (const prompt of [GAP_PROMPT, STEER_PROMPT, STEER_TEXT, RESTART_PROMPT, SAVED_PROMPT]) {
    const index = body.lastIndexOf(prompt);
    if (index > at) {
      at = index;
      found = prompt;
    }
  }
  return found;
}

test.skipIf(!tmuxAvailable())(
  "the TUI draws where a reply meets a tool call, a steer, a restart and a saved reply the same way, also after a resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    let held: { response: Response; release(): void } | null = null;
    let restarts = 0;
    const gateway = startDynamicFakeGateway((body) => {
      const { toolResults } = lastUserTurn(body);
      switch (boundaryPrompt(body)) {
        case GAP_PROMPT:
          // Text with no final newline, then a tool call.
          if (toolResults === 0) return storyReply({ text: "I will run the build", calls: [sh("sh build.sh")] });
          return fakeGatewayFinalText("The build ran. PIN_GAP_DONE");
        case STEER_PROMPT:
          held = heldStream("Here is the start of a long answer that the steer cuts");
          return held.response;
        case STEER_TEXT:
          return fakeGatewayFinalText("One line, as asked. PIN_STEER_DONE");
        case RESTART_PROMPT:
          restarts += 1;
          if (restarts === 1) return partialEof("Half an answer before the stream broke.");
          return fakeGatewayFinalText("The whole answer, once. PIN_RESTART_DONE");
        case SAVED_PROMPT:
          if (toolResults === 0) return storyReply({ calls: [sh("sh build.sh")] });
          return storyReply({});
        default:
          return new Response(`no scripted reply for ${JSON.stringify(body.slice(0, 80))}`, { status: 500 });
      }
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 120 });
    sessions.push(session);
    await session.waitForComposer();

    await session.sendText(GAP_PROMPT);
    await session.waitForReplyAndTurnEnd("PIN_GAP_DONE", TIMEOUT);

    await session.sendText(STEER_PROMPT);
    await session.waitForText("the steer cuts", TIMEOUT);
    await session.sendText(STEER_TEXT);
    await session.waitForReplyAndTurnEnd("PIN_STEER_DONE", TIMEOUT);
    (held as { release(): void } | null)?.release();

    await session.sendText(RESTART_PROMPT);
    await session.waitForReplyAndTurnEnd("PIN_RESTART_DONE", TIMEOUT);

    await session.sendText(SAVED_PROMPT);
    await session.waitForReplyAndTurnEnd("Done.", TIMEOUT);
    const screen = await session.waitForComposer(TIMEOUT);

    expectGolden("boundaries-screen", normalizeScreen(screen, root.root));
    expectGolden("boundaries-full-transcript", normalizeScreen(await fullTranscript(session), root.root));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: pinEnv(root, gateway),
      width: 100,
      height: 120,
    });
    sessions.push(resumed);
    await resumed.waitForText("PIN_GAP_DONE", TIMEOUT);
    expectGolden("boundaries-resumed", normalizeScreen(await resumed.waitForComposer(TIMEOUT), root.root));
  },
  TIMEOUT * 4,
);
