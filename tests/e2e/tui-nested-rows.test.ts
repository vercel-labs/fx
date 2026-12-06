// A command that calls an MCP tool through `fx mcp call` adds a row of its
// own for that call, which reaches the TUI straight from the tool's host: no
// protocol message carries it. The pin is the rows of the command's card and
// of the nested call, with their bytes and in their order, so drawing the
// cards from the turn's messages keeps the nested row where it is.
import { afterEach, expect, test } from "bun:test";
import { rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { createStoryRoot, storyReply, type StoryRoot } from "./fixtures/story-model";
import { FAKE_GATEWAY_MODEL, startDynamicFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";
import { ToolRows } from "./tool-rows";

const TIMEOUT = 90_000;
const DONE = "NESTED_ROWS_DONE";
// The built fx is found on PATH, so the rows name no folder of this machine.
const COMMAND = `fx mcp call mcp_fixture_echo '{"text":"hello"}' > mcp-out.txt 2> mcp-err.txt; echo "exit=$?"`;

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

test.skipIf(!tmuxAvailable())(
  "a command's own fx mcp call keeps its row and its place around the command's row",
  async () => {
    const rows = new ToolRows();
    const root = createStoryRoot();
    roots.push(root);
    const fixture = join(import.meta.dir, "fixtures", "mcp-modern-stdio.mjs");
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: { fixture: { type: "local", command: [process.execPath, fixture], enabled: true } },
    }));
    let replies = 0;
    const gateway = await startDynamicFakeGateway(async () => {
      replies += 1;
      if (replies === 1) return storyReply({ text: "I will call the tool from a command.", calls: [{ name: "shell", input: { action: "run", command: COMMAND, yield_time_ms: 30_000 } }] });
      return storyReply({ text: DONE });
    }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 }] });
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: {
        FX_TEST_TUI_ROWS: rows.file(root.root),
        PATH: `${dirname(FX_BIN)}:${process.env.PATH ?? ""}`,
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-nested-rows-key",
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
    await session.sendText("Call the tool from a command.");
    await session.waitForReplyAndTurnEnd(DONE, TIMEOUT);
    const pane = await session.waitForComposer(TIMEOUT);
    await session.kill();
    // The command's row, then the nested call's row under the same header.
    const lines = pane.split("\n").map((line) => line.trimEnd());
    const command = lines.findIndex((line) => line.startsWith("├ Ran fx mcp call"));
    expect(command).toBeGreaterThan(0);
    expect(lines[command + 1]).toBe("└ Used Fixture to echo");
    rows.expectGolden("tui-nested-rows", "a command's own fx mcp call keeps its row and its place around the command's row");
  },
  TIMEOUT,
);
