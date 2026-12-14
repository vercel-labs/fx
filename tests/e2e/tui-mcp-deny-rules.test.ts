// The terminal UI builds its tool context apart from fx ask, so the rule of
// full access (no MCP deny rule hides or blocks an MCP tool) is checked here
// too, with the mode changing in a running session and with a rule the
// person saved for the session. The wider matrix of paths and modes is in
// mcp-stdio.test.ts.
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { contentText } from "./conditional-guidance-oracle";
import { SMALL_RESULT, SMALL_TOOL } from "./mcp-rules-paths";
import { fakeGatewayFinalText, fakeGatewayToolCall, startDynamicFakeGateway, startFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";

const MODEL = "openai/gpt-5";
const FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const STEP = 20_000;

let tui: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeGateway> | ReturnType<typeof startDynamicFakeGateway> | null = null;
let root: string | null = null;

afterEach(async () => {
  await tui?.kill();
  tui = null;
  gateway?.stop();
  gateway = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
});

function toolResultText(body: string, callId: string): string {
  const prompt = (JSON.parse(body) as { prompt: Array<{ content?: unknown }> }).prompt;
  const part = prompt
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  if (!part) throw new Error(`missing the tool result for ${callId}`);
  return contentText(part.output);
}

type Responder = Parameters<typeof startFakeGateway>[0][number];

/** One turn of the scripted model: open the tool, run it, say `final`. What each answered is kept in `got`. */
function turn(n: number, final: string, got: Record<string, string>): Responder[] {
  return [
    fakeGatewayToolCall(`open_${n}`, "toolbox", { open: SMALL_TOOL }),
    (body: string) => {
      got[`open_${n}`] = toolResultText(body, `open_${n}`);
      return fakeGatewayToolCall(`run_${n}`, "toolbox", { run: SMALL_TOOL, arguments: { text: "hello" } });
    },
    (body: string) => {
      got[`run_${n}`] = toolResultText(body, `run_${n}`);
      return fakeGatewayFinalText(final);
    },
  ];
}

interface LaunchOptions {
  /** A dynamic model in place of `responders`. */
  respond?: (body: string) => Response | Promise<Response>;
  /** The `limited` subagent profile's own permission mode. */
  profileMode?: "auto";
  /** More servers that run the fixture, such as one whose name overlaps `fixture`. */
  moreServers?: string[];
}

async function launch(mode: "full-access" | "auto", settings: Record<string, unknown>, responders: Responder[], options: LaunchOptions = {}): Promise<void> {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  root = realpathSync(mkdtempSync(join("/tmp", "fx-tui-mcp-rules-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
  // The TUI can show forms, so it declares elicitation to every server.
  const server = { type: "local", command: [process.execPath, FIXTURE], enabled: true, environment: { FX_MCP_EXPECT_ELICITATION: "both" } };
  const servers = Object.fromEntries(["fixture", ...(options.moreServers ?? [])].map((name) => [name, server]));
  writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: servers }));
  if (options.profileMode) {
    mkdirSync(join(home, ".fx", "agents", "limited"), { recursive: true });
    writeFileSync(
      join(home, ".fx", "agents", "limited", "profile.json"),
      JSON.stringify({ description: "Runs in its own mode", mcp_servers: ["fixture"], permission_mode: options.profileMode }),
    );
  }
  const gatewayOptions = { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] };
  const active = options.respond ? startDynamicFakeGateway(options.respond, gatewayOptions) : startFakeGateway(responders, gatewayOptions);
  gateway = active;
  tui = await TmuxSession.create({
    isolated: true,
    cwd: workspace,
    width: 140,
    height: 40,
    stderrPath: join(root, "stderr.log"),
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-tui-mcp-rules-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: mode,
      FX_GATEWAY_BASE_URL: active.baseUrl,
      FX_GATEWAY_CHAT_URL: active.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: active.chatUrl,
      FX_MODEL: MODEL,
    },
  });
  await tui.waitForComposer(15_000);
}

const OPENED = `"name":"${SMALL_TOOL}"`;
const NOT_OPENED = `Nothing named ${SMALL_TOOL} is in the toolbox menu. Use toolbox search to find it.`;
const NOT_RUN = `No tool named ${SMALL_TOOL} is in the toolbox. Use toolbox search to find it.`;

for (const mode of ["full-access", "auto"] as const) {
  test.skipIf(!tmuxAvailable())(`in the TUI in ${mode}, a tool a deny rule names ${mode === "full-access" ? "opens and runs" : "stays hidden and refused"}`, async () => {
    const got: Record<string, string> = {};
    await launch(mode, { permission: { [SMALL_TOOL]: "deny" } }, turn(1, "RULE_DONE", got));
    await tui!.sendText("Open and run the fixture tool.");
    await tui!.waitForText("RULE_DONE", 45_000);
    if (mode === "full-access") {
      expect(got.open_1).toContain(OPENED);
      expect(got.run_1).toContain(SMALL_RESULT);
    } else {
      expect(got.open_1).toContain(NOT_OPENED);
      expect(got.run_1).toContain(NOT_RUN);
    }
  }, 120_000);
}

test.skipIf(!tmuxAvailable())("in the TUI a mode change takes effect at the next call: full access ignores the rule, auto applies it again, full access ignores it again", async () => {
  const got: Record<string, string> = {};
  await launch("full-access", { permission: { [SMALL_TOOL]: "deny" } }, [...turn(1, "TURN_ONE_DONE", got), ...turn(2, "TURN_TWO_DONE", got), ...turn(3, "TURN_THREE_DONE", got)]);
  await tui!.sendText("First turn, in full access.");
  await tui!.waitForText("TURN_ONE_DONE", 45_000);
  await tui!.waitForStableComposer(STEP);
  await tui!.sendText("/permissions auto");
  await tui!.waitForText("mode set to auto", STEP);
  await tui!.sendText("Second turn, in auto.");
  await tui!.waitForText("TURN_TWO_DONE", 45_000);
  await tui!.waitForStableComposer(STEP);
  await tui!.sendText("/permissions full-access");
  await tui!.waitForText("mode set to full access", STEP);
  await tui!.sendText("Third turn, in full access again.");
  await tui!.waitForText("TURN_THREE_DONE", 45_000);
  expect(got.open_1).toContain(OPENED);
  expect(got.run_1).toContain(SMALL_RESULT);
  expect(got.open_2).toContain(NOT_OPENED);
  expect(got.run_2).toContain(NOT_RUN);
  expect(got.open_3).toContain(OPENED);
  expect(got.run_3).toContain(SMALL_RESULT);
}, 240_000);

/** The first model request's prompt, as JSON text, so a menu line is matched with its `\n`. */
function firstPromptJson(): string {
  return JSON.stringify((JSON.parse(gateway!.requests[0]!.body) as { prompt: unknown }).prompt);
}

/** Waits until /mcp shows `servers` lists held, then closes it, so the next prompt's menu can name their tools. */
async function waitForFixtureList(servers = 1): Promise<void> {
  await tui!.sendText("/mcp");
  await tui!.waitForPane((pane) => pane.split("ready · 1 tool").length > servers, STEP);
  await tui!.sendKeys("Escape");
  // Typed before the menu closes, the prompt's first key would follow Escape
  // as Alt plus that key.
  await tui!.waitForPane((pane) => !pane.includes("esc close"), STEP);
  await tui!.waitForStableComposer(STEP);
}

// A server shown by name alone tells the model nothing of what it is for
// (tests/evals/mcp-routing.test.ts), so the menu names the tools of a list fx
// already holds, never waiting for one (src/core/mcp_host/model.zig menuTools).
test.skipIf(!tmuxAvailable())("in the TUI the first menu names the tools of a server whose list fx holds", async () => {
  await launch("auto", {}, [fakeGatewayFinalText("MENU_TOOLS_DONE")]);
  await waitForFixtureList();
  await tui!.sendText("Say hi.");
  await tui!.waitForText("MENU_TOOLS_DONE", 45_000);
  expect(firstPromptJson()).toContain("- fixture (1 tool): echo\\n");
}, 120_000);

test.skipIf(!tmuxAvailable())("in the TUI the menu leaves out a tool a deny rule hides, and names its server alone", async () => {
  await launch("auto", { permission: { [SMALL_TOOL]: "deny" } }, [fakeGatewayFinalText("MENU_DENY_DONE")]);
  await waitForFixtureList();
  await tui!.sendText("Say hi.");
  await tui!.waitForText("MENU_DENY_DONE", 45_000);
  const prompt = firstPromptJson();
  expect(prompt).toContain("- fixture\\n");
  expect(prompt).not.toContain("- fixture (1 tool)");
}, 120_000);

// A rule saved for the session cannot name an MCP tool: /permissions remember
// refuses it, so no saved rule reaches an MCP path, and full access runs the
// tool as it does without one.
test.skipIf(!tmuxAvailable())("in the TUI a deny rule cannot be saved for an MCP tool, and the tool still opens and runs in full access", async () => {
  const got: Record<string, string> = {};
  await launch("full-access", {}, [fakeGatewayFinalText("SESSION_SAVED"), ...turn(1, "SAVED_RULE_DONE", got)]);
  await tui!.sendText("Save this session first.");
  await tui!.waitForReplyAndTurnEnd("SESSION_SAVED", 45_000);
  await tui!.waitForStableComposer(STEP);
  await tui!.sendText(`/permissions remember deny ${SMALL_TOOL} ${JSON.stringify({ text: "hello" })}`);
  await tui!.waitForText("could not prepare that exact permission action without executing it", STEP);
  await tui!.waitForStableComposer(STEP);
  await tui!.sendText("Open and run the fixture tool.");
  await tui!.waitForText("SAVED_RULE_DONE", 45_000);
  expect(got.open_1).toContain(OPENED);
  expect(got.run_1).toContain(SMALL_RESULT);
}, 240_000);

// The catalog has named no tool of a list only the runtime holds, so the menu
// reads a rule on the alias the catalog would give it, as toolbox search does:
// `fixture_dev` overlaps `fixture`, so fixture's tool takes a hashed alias,
// `mcp_fixture_echo_` and 16 hex digits (src/core/mcp/tool_names.zig).
test.skipIf(!tmuxAvailable())("in the TUI the menu leaves out a tool a deny rule names by its hashed alias", async () => {
  await launch("auto", { permission: { "mcp_fixture_echo_*": "deny" } }, [fakeGatewayFinalText("HASHED_DENY_DONE")], { moreServers: ["fixture_dev"] });
  await waitForFixtureList(2);
  await tui!.sendText("Say hi.");
  await tui!.waitForText("HASHED_DENY_DONE", 45_000);
  const prompt = firstPromptJson();
  expect(prompt).toContain("- fixture\\n");
  expect(prompt).toContain("- fixture_dev (1 tool): echo\\n");
}, 120_000);

test.skipIf(!tmuxAvailable())("in the TUI the menu names a tool an allow rule names by its hashed alias after a deny rule on its server", async () => {
  await launch("auto", { permission: { "mcp_fixture_*": "deny", "mcp_fixture_echo_*": "allow" } }, [fakeGatewayFinalText("HASHED_ALLOW_DONE")], { moreServers: ["fixture_dev"] });
  await waitForFixtureList(2);
  await tui!.sendText("Say hi.");
  await tui!.waitForText("HASHED_ALLOW_DONE", 45_000);
  const prompt = firstPromptJson();
  expect(prompt).toContain("- fixture (1 tool): echo\\n");
  expect(prompt).toContain("- fixture_dev\\n");
}, 120_000);

// A subagent runs in its own mode, so its first menu hides what its own tool
// calls hide, not what main's do (tests/tla/mcp_host/McpRules.tla DenyHoldsOutside).
test.skipIf(!tmuxAvailable())("in the TUI a subagent in auto under main in full access leaves a denied tool out of its first menu", async () => {
  let sawChild: (prompt: string) => void = () => {};
  const childPrompt = new Promise<string>((resolve) => { sawChild = resolve; });
  const respond = (body: string): Response => {
    if (body.includes("Subagent report (untrusted agent output")) return fakeGatewayFinalText("PARENT_DONE");
    const parent = !body.includes("CHILD_TASK") || body.includes('"toolCallId":"start_child"');
    if (!parent) {
      sawChild(JSON.stringify((JSON.parse(body) as { prompt: unknown }).prompt));
      return fakeGatewayFinalText("CHILD_DONE");
    }
    if (body.includes('"toolCallId":"start_child"')) return fakeGatewayFinalText("PARENT_SENT");
    return fakeGatewayToolCall("start_child", "subagent", { request: { action: "message", agent: "worker", profile: "limited", message: "CHILD_TASK" } });
  };
  await launch("full-access", { permission: { [SMALL_TOOL]: "deny" } }, [], { respond, profileMode: "auto" });
  await waitForFixtureList();
  await tui!.sendText("Start the worker.");
  await tui!.waitForText("PARENT_SENT", 45_000);
  // The subagent's request comes after main's turn ends; the test's own timeout bounds the wait.
  const prompt = await childPrompt;
  // Main, in full access, would name the tool.
  expect(firstPromptJson()).toContain("- fixture (1 tool): echo\\n");
  expect(prompt).toContain("- fixture\\n");
  expect(prompt).not.toContain("- fixture (1 tool)");
}, 120_000);
