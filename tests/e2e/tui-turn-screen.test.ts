// The TUI's screen for each kind of fact a turn reports, pinned as text:
// assistant text with a table, code and a rule, a shell call with its output,
// an edit with its diff, a reply cut off at its output limit, a request that
// fails, and a compaction. The TUI is moving from reading its own worker
// events to reading the same protocol messages a joining client reads
// (`docs/fx-architect-build/slices.md` S14c), and these screens must not
// change on the way. Run with UPDATE_TUI_TURN_SCREEN=1 to write the goldens.
import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createStoryRoot, sh, storyReply, type StoryCall, type StoryRoot } from "./fixtures/story-model";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { onlySessionId } from "./saved-sessions";
import { ToolRows } from "./tool-rows";
import { FX_BIN } from "../evals/eval-helpers";

const TIMEOUT = 90_000;
const GOLDEN_DIR = join(import.meta.dir, "fixtures", "tui-turn-screen");
const UPDATE = process.env.UPDATE_TUI_TURN_SCREEN === "1";

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

const TURN_PROMPT = "PIN_TURN the desktop build is broken, can you fix it?";
const LENGTH_PROMPT = "PIN_LENGTH explain the change";
const FAIL_PROMPT = "PIN_FAIL try once more";
const FINAL_REPLY = [
  "Fixed the build: `start()` now passes one options object.",
  "",
  "| File | Change |",
  "| --- | --- |",
  "| desktop/src/main.ts | one call |",
  "",
  "```ts",
  "const win = createWindow({ url, width: 1280, height: 800 });",
  "```",
  "",
  "---",
  "",
  "PIN_TURN_DONE",
].join("\n");

const FIX: StoryCall = {
  name: "edit_file",
  input: {
    path: "desktop/src/main.ts",
    old_string: "  const win = createWindow(url, 1280, 800);",
    new_string: "  const win = createWindow({ url, width: 1280, height: 800 });",
  },
};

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

/** Which of the test's prompts a request answers: the one the body names last. */
function pinPrompt(body: string): string | undefined {
  let found: string | undefined;
  let at = -1;
  for (const prompt of [TURN_PROMPT, LENGTH_PROMPT, FAIL_PROMPT]) {
    const index = body.lastIndexOf(prompt);
    if (index > at) {
      at = index;
      found = prompt;
    }
  }
  return found;
}

function startPinGateway() {
  let lengthReplies = 0;
  return startDynamicFakeGateway((body) => {
    const { toolResults } = lastUserTurn(body);
    const text = pinPrompt(body) ?? "";
    if (text.includes("PIN_TURN")) {
      if (toolResults === 0) return storyReply({ text: "I will run the build first.", calls: [sh("sh build.sh")] });
      if (toolResults === 1) return storyReply({ text: "The build fails on the old call. I will fix it.", calls: [FIX] });
      if (toolResults === 2) return storyReply({ calls: [sh("sh build.sh")] });
      return storyReply({ text: FINAL_REPLY });
    }
    if (text.includes("PIN_LENGTH")) {
      lengthReplies += 1;
      if (lengthReplies === 1) {
        return fakeGatewaySse([
          { type: "text-delta", id: "length_text", delta: "The change passes one object" },
          { type: "finish", finishReason: { unified: "length", raw: "length" } },
        ]);
      }
      return fakeGatewayFinalText(" instead of three arguments. PIN_LENGTH_DONE");
    }
    if (text.includes("PIN_FAIL")) {
      return Response.json({ error: { message: "Synthetic request rejection" } }, { status: 400 });
    }
    return new Response(`no scripted reply for ${JSON.stringify(text.slice(0, 80))}`, { status: 500 });
  });
}

/** The running test's card rows (`tool-rows.ts`), which it compares with its golden once it passes. */
let toolRows = new ToolRows();

/** A terminal test whose sessions' card rows are pinned too. */
function pinnedTest(name: string, body: () => Promise<void>, timeout?: number) {
  test.skipIf(!tmuxAvailable())(
    name,
    async () => {
      toolRows = new ToolRows();
      await body();
      toolRows.expectGolden("tui-turn-screen", name);
    },
    timeout,
  );
}

function pinEnv(root: StoryRoot, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    FX_TEST_TUI_ROWS: toolRows.file(root.root),
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-turn-screen-key",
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
 * footer's passing message, and the test's folder.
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

pinnedTest(
  "the TUI draws a turn's text, tools, diff, output limit and failure the same way",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const gateway = startPinGateway();
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 120 });
    sessions.push(session);
    await session.waitForComposer();

    await session.sendText(TURN_PROMPT);
    await session.waitForReplyAndTurnEnd("PIN_TURN_DONE", TIMEOUT);
    await session.sendText(LENGTH_PROMPT);
    await session.waitForReplyAndTurnEnd("PIN_LENGTH_DONE", TIMEOUT);
    await session.sendText(FAIL_PROMPT);
    await session.waitForText("Synthetic request rejection", TIMEOUT);
    const screen = await session.waitForComposer(TIMEOUT);

    expectGolden("turns-screen", normalizeScreen(screen, root.root));
    expectGolden("turns-full-transcript", normalizeScreen(await fullTranscript(session), root.root));
  },
  TIMEOUT * 3,
);

// Ctrl+O's review rows for a file a write creates and for one a write
// empties, every line removed (no fx tool deletes a file with a diff). The
// pin is the full transcript; the small edit's rows are in the turn pin above.
const REVIEW_DONE = "PIN_REVIEW_DONE";
const NEW_FILE = ["# Notes", "", "- first", "- second"].join("\n") + "\n";

pinnedTest(
  "the TUI draws Ctrl+O's review rows for a new file and an emptied file the same way",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const gateway = startDynamicFakeGateway((body) => {
      const { toolResults } = lastUserTurn(body);
      if (toolResults === 0) return storyReply({ text: "I will write the notes.", calls: [{ name: "write_file", input: { path: "notes/new.md", content: NEW_FILE } }] });
      if (toolResults === 1) return storyReply({ text: "I will empty the window file.", calls: [{ name: "write_file", input: { path: "desktop/src/window.ts", content: "" } }] });
      return storyReply({ text: REVIEW_DONE });
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 120 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Write the notes and empty the window file.");
    await session.waitForReplyAndTurnEnd(REVIEW_DONE, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expectGolden("review-full-transcript", normalizeScreen(await fullTranscript(session), root.root));
  },
  TIMEOUT * 2,
);

// A new empty file, which the host's preview words as "empty file", and a new
// file whose path is long enough, once its control bytes are written as text,
// for the host to cut it at its start. The pins are the screen and Ctrl+O.
const EMPTY_DONE = "PIN_EMPTY_DONE";
// Six folders of 200 control bytes each: 1,200 bytes on disk, about 4,800 as text.
const CUT_FOLDERS = Array.from({ length: 6 }, () => "\u0001".repeat(200));
const CUT_PATH = [...CUT_FOLDERS, "cut.txt"].join("/");

pinnedTest(
  "the TUI draws a new empty file and a file whose path the host cuts the same way",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    mkdirSync(join(root.workspace, ...CUT_FOLDERS), { recursive: true });
    const gateway = startDynamicFakeGateway((body) => {
      const { toolResults } = lastUserTurn(body);
      if (toolResults === 0) return storyReply({ text: "I will add the empty notes file.", calls: [{ name: "write_file", input: { path: "notes/empty.md", content: "" } }] });
      if (toolResults === 1) return storyReply({ text: "I will write the deep file.", calls: [{ name: "write_file", input: { path: CUT_PATH, content: "deep\n" } }] });
      return storyReply({ text: EMPTY_DONE });
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 120 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Add the empty notes file and the deep file.");
    await session.waitForReplyAndTurnEnd(EMPTY_DONE, TIMEOUT);
    const screen = await session.waitForComposer(TIMEOUT);
    expectGolden("empty-and-cut-screen", normalizeScreen(screen, root.root));
    expectGolden("empty-and-cut-full-transcript", normalizeScreen(await fullTranscript(session), root.root));
  },
  TIMEOUT * 2,
);

// A file of 60,000 lines, about 4.8 MB, written over with one line, so its
// review rows, every old line removed, pass the 4 MiB that a file change
// carries, while the call's arguments stay small enough for Ctrl+O's page. The
// pin is Ctrl+O's last page, where the full transcript opens: the rows the
// file change carries, then the same cut notice as the resumed session's.
const LARGE_DONE = "PIN_LARGE_DONE";
const LARGE_OLD = Array.from({ length: 60_000 }, (_, index) => `old ${String(index + 1).padStart(5, "0")} ${"x".repeat(68)}`).join("\n") + "\n";

pinnedTest(
  "the TUI draws Ctrl+O's last page for a change past the review limit the same way",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    mkdirSync(join(root.workspace, "data"), { recursive: true });
    writeFileSync(join(root.workspace, "data", "large.txt"), LARGE_OLD);
    const gateway = startDynamicFakeGateway((body) => {
      const { toolResults } = lastUserTurn(body);
      if (toolResults === 0) return storyReply({ text: "I will write the large file.", calls: [{ name: "write_file", input: { path: "data/large.txt", content: "new\n" } }] });
      return storyReply({ text: LARGE_DONE });
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 40 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Write the large file.");
    await session.waitForReplyAndTurnEnd(LARGE_DONE, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendKeys("C-o");
    await session.waitForText("esc close", TIMEOUT);
    await Bun.sleep(500);
    const last = await session.capturePane();
    await session.sendKeys("C-o");
    await session.waitForComposer(TIMEOUT);
    expectGolden("large-change-last-page", normalizeScreen(last, root.root));

    // The resumed session's Ctrl+O ends with the same review rows and notice.
    await session.kill();
    const resumed = await TmuxSession.create({ cmd: [FX_BIN, "--resume", onlySessionId(root.home)].map(shellQuote).join(" "), cwd: root.workspace, env: pinEnv(root, gateway), width: 100, height: 40 });
    sessions.push(resumed);
    await resumed.waitForComposer(TIMEOUT);
    await resumed.sendKeys("C-o");
    await resumed.waitForText("esc close", TIMEOUT);
    await Bun.sleep(500);
    const resumedLast = await resumed.capturePane();
    const reviewEnd = (page: string) => page.split("\n").map((line) => line.trimEnd()).filter((line) => line.includes("│")).slice(-12);
    expect(reviewEnd(resumedLast)).toEqual(reviewEnd(last));
    expect(reviewEnd(last).at(-1)).toContain("more rows not saved ⋯");
  },
  TIMEOUT * 2,
);

// A long reply gives the manual compaction work to do; the pin is what the
// screen shows after the reply.
const SEED_DONE = "PIN_SEED_DONE";
const HANDOFF = "Facts:\nF1: PIN_HANDOFF: the desktop build passes; follow the latest user request.";

pinnedTest(
  "the TUI draws a manual compaction the same way",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const gateway = startDynamicFakeGateway((body) => {
      const request = JSON.parse(body) as { toolChoice?: { type?: string }; tools?: unknown[] };
      if (request.toolChoice?.type === "none" && (request.tools?.length ?? 0) === 0) return fakeGatewayFinalText(HANDOFF);
      // No usage: fx sizes the history by its text.
      const turn = (body.match(/PIN_SEED write part/g) ?? []).length;
      return fakeGatewaySse([
        { type: "text-delta", id: "seed_text", delta: `${"history alpha beta gamma delta sample line\n".repeat(1600)}${SEED_DONE}_${turn}` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...pinEnv(root, gateway), FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` },
      width: 100,
      height: 40,
    });
    sessions.push(session);
    await session.waitForComposer();
    // The newest turn stays as it is, so an older one gives the compaction its work.
    for (const turn of [1, 2]) {
      await session.sendText(`PIN_SEED write part ${turn} of the history`);
      await session.waitForReplyAndTurnEnd(`${SEED_DONE}_${turn}`, TIMEOUT);
    }
    await session.sendText("/compact");
    await session.waitForPane((pane) => /Compacted|compacted/.test(pane) && !/Compacting \d+%/.test(pane), TIMEOUT);
    const screen = await session.waitForComposer(TIMEOUT);
    const lines = normalizeScreen(screen, root.root).split("\n");
    const after = lines.slice(lines.findIndex((line) => line.includes(`${SEED_DONE}_2`)));
    expectGolden("compaction-screen", after.join("\n"));
  },
  TIMEOUT * 2,
);
