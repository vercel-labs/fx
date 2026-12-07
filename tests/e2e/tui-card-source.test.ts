// The TUI's main agent's tool cards are drawn from its own turn's protocol
// messages (S14c-2): every card event the screen draws for the main agent was
// queued by the message reader (`src/core/app/tui_tool_reader.zig`), none by
// the engine's own path, and each card's events come in the order the turn
// made them. fx writes where each event came from to FX_TEST_TUI_ROWS
// (`tui_messages.testSource`).
import { afterEach, expect, test } from "bun:test";
import { readFileSync, rmSync } from "node:fs";
import { createStoryRoot, sh, storyReply, type StoryRoot } from "./fixtures/story-model";
import { FAKE_GATEWAY_MODEL, startDynamicFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";
import { ToolRows } from "./tool-rows";

const TIMEOUT = 90_000;
const DONE = "CARD_SOURCE_DONE";

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

test.skipIf(!tmuxAvailable())(
  "every card event the TUI draws for its main agent comes from the turn's messages, in the turn's order",
  async () => {
    const rows = new ToolRows();
    const root = createStoryRoot();
    roots.push(root);
    let replies = 0;
    const gateway = await startDynamicFakeGateway(async () => {
      replies += 1;
      if (replies === 1) return storyReply({ text: "I will read, run and edit.", calls: [{ name: "read_file", input: { path: "desktop/src/main.ts" } }, sh("sh build.sh")] });
      if (replies === 2) return storyReply({ calls: [{ name: "edit_file", input: { path: "desktop/src/main.ts", old_string: "createTray } from", new_string: "createTrayIcon } from" } }] });
      return storyReply({ text: DONE });
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }] });
    gateways.push(gateway);
    const rowsFile = rows.file(root.root);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: {
        FX_TEST_TUI_ROWS: rowsFile,
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-card-source-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "full-access",
        FX_SOUND: "0",
        NO_COLOR: "1",
      },
      width: 120,
      height: 40,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Read, run and edit.");
    await session.waitForReplyAndTurnEnd(DONE, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.kill();

    const sources = readFileSync(rowsFile, "utf8")
      .split("\n")
      .filter((line) => line.trim())
      .map((line) => JSON.parse(line))
      .filter((line) => line.source !== undefined) as Array<{ call: string; event: string; source: string }>;
    // Three calls: each started, showed a row and ended, from the messages only.
    expect(sources.filter((line) => line.source === "engine")).toEqual([]);
    const calls = [...new Set(sources.map((line) => line.call))];
    expect(calls).toHaveLength(3);
    for (const call of calls) {
      const events = sources.filter((line) => line.call === call).map((line) => line.event);
      expect(events.filter((event) => event === "authoritative_started")).toHaveLength(1);
      expect(events.filter((event) => event === "terminal")).toHaveLength(1);
      // The card starts before it shows a row, and ends last.
      expect(events.indexOf("authoritative_started")).toBeLessThan(events.indexOf("progress"));
      expect(events.filter((event) => event !== "diff_block").at(-1)).toBe("terminal");
    }
    // The edit's diff block, once, from the messages too.
    expect(sources.filter((line) => line.event === "diff_block")).toHaveLength(1);
  },
  TIMEOUT,
);
