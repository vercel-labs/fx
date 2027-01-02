import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import {
  existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync,
  readlinkSync, realpathSync, rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import { basename, dirname, join } from "node:path";
import { cleanupIsolatedTestHome, makeSkillFixtureRoot, runFx } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import { parseToolResultJson, stripCarriedContextNotes } from "./tool-result-json";
import { fakeGatewayFinalText, fakeGatewaySse, fakeGatewayToolCall, startDynamicFakeGateway, startFakeGateway } from "./tmux-helpers";
import { manyMcpServerName, startManyMcpHttpServers } from "./fixtures/mcp-many";

// The toolbox: fx sends its built-in tools as they are, plus one `toolbox`
// tool, and lists skills, MCP servers, and custom tools in a short menu
// instead of sending all of them. The model opens an entry, or runs a tool,
// through `toolbox`; what it opens arrives at the end of the conversation, so
// no request ever changes what an earlier request sent.

const MODEL = "openai/gpt-5";
const MODERN_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const MCP_TOOL = "mcp_fixture_echo";
const MCP_RESULT = "TOOLBOX_MCP_TOOL_RESULT";
const SKILL_BODY = "TOOLBOX_SKILL_BODY: review each changed file and cite file:line.";

// The built-in tools `fx ask --no-save` sends, in order, with toolbox in the
// place of the tools it replaces. `subagent` needs a saved session, and
// `ask_user_question` someone to answer it.
const NO_SAVE_TOOLS = [
  "read_file",
  "glob_files",
  "grep_files",
  "edit_file",
  "write_file",
  "shell",
  "toolbox",
  "web_fetch",
  "exa_search",
  "read_tool_result",
  // The gateway adds fx's vision tool for models without native image input.
  "vision",
];
const REPLACED_TOOLS = ["capability_search", "mcp_select_tool", "skill", "install_skill"];
// How a toolbox change note opens (src/core/tooling/toolbox.zig renderChangeNote).
const TOOLBOX_CHANGE_NOTE = "The toolbox now holds something other than the toolbox menu above lists.";

type Root = { root: string; home: string; workspace: string; wireLogPath: string };

const cleanupRoots: string[] = [];
let gateway: ReturnType<typeof startFakeGateway> | null = null;

afterEach(() => {
  gateway?.stop();
  gateway = null;
  for (const dir of cleanupRoots.splice(0)) cleanupIsolatedTestHome(dir);
});

function createRoot(): Root {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = makeSkillFixtureRoot("0-", "/tmp");
  cleanupRoots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const wireLogPath = join(root, "mcp-wire.jsonl");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command: [process.execPath, MODERN_FIXTURE],
          enabled: true,
          environment: {
            FX_MCP_WIRE_LOG: wireLogPath,
            FX_MCP_PID_PATH: join(root, "mcp.pid"),
            FX_MCP_MODE: "normal",
            FX_MCP_RESULT_TEXT: MCP_RESULT,
          },
        },
      },
    }),
  );
  writeSkill(home, "demo-review", "Review one pull request and report problems with file:line cites.", SKILL_BODY);
  writeSkill(home, "demo-release", "Cut a release from the changelog to the public download.", "Release steps.");
  return { root, home, workspace, wireLogPath };
}

function writeSkill(home: string, name: string, description: string, skillBody: string) {
  const dir = join(home, ".fx", "skills", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: ${description}\n---\n\n# ${name}\n\n${skillBody}\n`);
}

// A skill whose description is a YAML block, so its lines keep their breaks.
function writeBlockSkill(home: string, name: string, lines: string[]) {
  const dir = join(home, ".fx", "skills", name);
  mkdirSync(dir, { recursive: true });
  const block = lines.map((line) => `  ${line}`).join("\n");
  writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: |\n${block}\n---\n\n# ${name}\n\nBody.\n`);
}

function env(root: Root, active: ReturnType<typeof startFakeGateway>) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-toolbox-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: active.baseUrl,
    FX_GATEWAY_CHAT_URL: active.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: active.chatUrl,
    FX_MODEL: MODEL,
  };
}

function start(steps: unknown[]) {
  gateway = startFakeGateway(steps as never, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  return gateway;
}

type Body = { prompt: Array<Record<string, unknown>>; tools?: Array<Record<string, unknown>> };

function body(raw: string): Body {
  return JSON.parse(raw) as Body;
}

function toolNames(request: Body): string[] {
  return (request.tools ?? []).map((tool) => String(tool.name ?? tool.id));
}

// The tool name a request gives the result of call `id`. Providers match it
// against the name of the call it answers, which for a run is toolbox.
function toolResultName(request: Body, id: string): string | undefined {
  for (const message of request.prompt) {
    if (message.role !== "tool" || !Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result" && part.toolCallId === id) return String(part.toolName);
    }
  }
  return undefined;
}

function systemTexts(request: Body): string[] {
  return request.prompt.filter((message) => message.role === "system").map((message) => contentText(message.content));
}

// Model requests carry tools; fx's side requests, such as the session title,
// carry none.
function modelRequests(active: ReturnType<typeof startFakeGateway>): string[] {
  return active.requests.map((request) => request.body).filter((raw) => (body(raw).tools ?? []).length > 0);
}

// Cache markers sit on the newest message on purpose and move as the
// conversation grows; everything else must stay byte-for-byte the same.
function withoutCacheMarkers(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(withoutCacheMarkers);
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [key, item] of Object.entries(value)) {
      if (key === "providerOptions") continue;
      out[key] = withoutCacheMarkers(item);
    }
    return out;
  }
  return value;
}

// Every request starts with exactly what the request before it sent: the same
// tools, and its messages as a prefix of the next request's.
function expectEveryRequestExtendsThePrevious(raws: string[]) {
  for (let i = 1; i < raws.length; i++) {
    const before = body(raws[i - 1]!);
    const after = body(raws[i]!);
    expect(JSON.stringify(after.tools)).toBe(JSON.stringify(before.tools));
    const earlier = before.prompt.map((message) => JSON.stringify(withoutCacheMarkers(message)));
    const later = after.prompt.slice(0, earlier.length).map((message) => JSON.stringify(withoutCacheMarkers(message)));
    expect(later).toEqual(earlier);
  }
}

function toolResultText(request: Body, callId: string): string {
  for (const message of request.prompt) {
    if (message.role !== "tool" || !Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.toolCallId === callId) return JSON.stringify(part.output ?? part.result ?? part);
    }
  }
  return "";
}

// The text a tool result carries, as the model reads it.
function resultValue(request: Body, callId: string): string {
  const raw = toolResultText(request, callId);
  if (!raw) return "";
  const wrapped = JSON.parse(raw) as { value?: unknown };
  return typeof wrapped.value === "string" ? wrapped.value : JSON.stringify(wrapped.value ?? "");
}

type SearchRow = { name: string; arguments?: { properties?: Record<string, unknown>; required?: string[] }; open_for_arguments?: boolean };

function wireCalls(path: string): Array<Record<string, any>> {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line))
    .filter((entry) => entry.message?.method === "tools/call");
}

describe("toolbox", () => {
  test("the first request sends the built-in tools, toolbox, and a short menu instead of the skill list and MCP block", async () => {
    const root = createRoot();
    const active = start([fakeGatewayFinalText("TOOLBOX_MENU_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Say hi."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const first = body(modelRequests(active)[0]!);

    expect(toolNames(first)).toEqual(NO_SAVE_TOOLS);
    for (const replaced of REPLACED_TOOLS) expect(toolNames(first)).not.toContain(replaced);

    // The toolbox tool itself names nothing from this profile, so its
    // definition is the same in every workspace.
    const toolbox = (first.tools ?? []).find((tool) => tool.name === "toolbox")!;
    expect(JSON.stringify(toolbox)).not.toContain("demo-review");
    expect(JSON.stringify(toolbox)).not.toContain("fixture");

    const system = systemTexts(first).join("\n");
    expect(system).not.toContain("<available_skills>");
    expect(system).not.toContain("Use named skills and clearly matching skills");
    expect(system).toContain("Read selected skills completely, including required references.");
    expect(system).not.toContain("Configured MCP servers visible to this model turn");
    const menu = systemTexts(first).find((text) => text.includes("demo-review"));
    expect(menu).toBeDefined();
    expect(menu).toContain("demo-review: Review one pull request and report problems with file:line cites.");
    expect(menu).toContain("demo-release: Cut a release from the changelog to the public download.");
    // fx ask starts no MCP server before its first request and never waits
    // for one there, so the menu names the server alone.
    expect(menu).toContain("- fixture\n");
    expect(menu).toContain("install_skill");
  }, 40_000);

  test("the toolbox menu cuts a block description after a line break without the punctuation before the cut", async () => {
    const root = createRoot();
    const x96 = "x".repeat(96);
    writeBlockSkill(root.home, "cut-comma-nl", [`${"a".repeat(98)},`, "second line without a period"]);
    writeBlockSkill(root.home, "cut-semi-nl", [`${"b".repeat(98)};`, "second line without a period"]);
    writeBlockSkill(root.home, "cut-colon-nl", [`${"c".repeat(98)}:`, "second line without a period"]);
    // Longer than the catalog's 200 characters, so the catalog cut ends the
    // description at the space after ",\n", and the menu cuts that again.
    writeBlockSkill(root.home, "cut-catalog-nl", [`${x96},`, ` ${"q".repeat(300)}`]);
    const active = start([fakeGatewayFinalText("TOOLBOX_BLOCK_MENU_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Say hi."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const first = body(modelRequests(active)[0]!);
    const menu = systemTexts(first).find((text) => text.includes("<toolbox>")) ?? "";
    const lines = menu.split("\n");
    expect(lines).toContain(`- cut-comma-nl: ${"a".repeat(98)}…`);
    expect(lines).toContain(`- cut-semi-nl: ${"b".repeat(98)}…`);
    expect(lines).toContain(`- cut-colon-nl: ${"c".repeat(98)}…`);
    expect(lines).toContain(`- cut-catalog-nl: ${x96}...`);
  }, 40_000);

  test("the toolbox menu ends a cut word at a line break, and keeps the word when the cut falls on one", async () => {
    const root = createRoot();
    // The last whitespace before the 100-byte cut is a line break past its middle.
    writeBlockSkill(root.home, "cut-at-break", ["m".repeat(60), "n".repeat(60)]);
    // The cut falls right on a line break, after a space past its middle.
    writeBlockSkill(root.home, "cut-on-break", [`${"p".repeat(60)} ${"r".repeat(39)}`, "s".repeat(60)]);
    const active = start([fakeGatewayFinalText("TOOLBOX_BREAK_MENU_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Say hi."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const menu = systemTexts(body(modelRequests(active)[0]!)).find((text) => text.includes("<toolbox>")) ?? "";
    const lines = menu.split("\n");
    expect(lines).toContain(`- cut-at-break: ${"m".repeat(60)}…`);
    expect(lines).toContain(`- cut-on-break: ${"p".repeat(60)} ${"r".repeat(39)}…`);
  }, 40_000);

  test("with toolbox denied, the skill catalog ends a cut description at a line break", async () => {
    const root = createRoot();
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { toolbox: "deny" } }));
    // Over the catalog's 200 characters; the last whitespace before its cut is the line break.
    writeBlockSkill(root.home, "catalog-at-break", [`${"w".repeat(120)} ${"x".repeat(60)}`, "y".repeat(100)]);
    const active = start([fakeGatewayFinalText("TOOLBOX_DENIED_CATALOG_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Say hi."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const system = systemTexts(body(modelRequests(active)[0]!)).join("\n");
    expect(system).toContain("<available_skills>");
    expect(system).not.toContain("Use named skills and clearly matching skills");
    expect(system).toContain("Read selected skills completely, including required references.");
    expect(system).toContain(`${"w".repeat(120)} ${"x".repeat(60)}...`);
    expect(system).not.toContain(`${"w".repeat(120)}...`);
  }, 40_000);

  test("toolbox opens an MCP server and runs its tool without changing anything earlier requests sent", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("open_fixture", "toolbox", { open: "fixture" }),
      fakeGatewayToolCall("run_echo", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
      fakeGatewayFinalText("TOOLBOX_RUN_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Use the fixture echo tool."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_RUN_DONE");

    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    expect(toolResultText(body(raws[1]!), "open_fixture")).toContain(MCP_TOOL);
    expect(toolResultText(body(raws[2]!), "run_echo")).toContain(MCP_RESULT);
    expect(toolResultName(body(raws[2]!), "run_echo")).toBe("toolbox");

    const calls = wireCalls(root.wireLogPath);
    expect(calls).toHaveLength(1);
    expect(calls[0]!.message.params.name).toBe("echo");
    expect(calls[0]!.message.params.arguments).toEqual({ text: "hello" });

    // fx ask reports the tool that actually ran.
    const json = JSON.parse(result.stdout);
    expect((json.tool_calls as Array<{ name: string }>).map((call) => call.name)).toContain(MCP_TOOL);

    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("toolbox opens a skill and returns its instructions", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo-review" }),
      fakeGatewayFinalText("TOOLBOX_SKILL_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Review this change."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(2);
    expect(toolResultText(body(raws[1]!), "open_skill")).toContain("TOOLBOX_SKILL_BODY");
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("toolbox opens a built-in tool behind it and returns its definition", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("open_builtin", "toolbox", { open: "install_skill" }),
      fakeGatewayFinalText("TOOLBOX_BUILTIN_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Install a skill."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(2);
    const opened = toolResultText(body(raws[1]!), "open_builtin");
    // The result arrives JSON-encoded, so match words rather than quoting.
    expect(opened).toContain("install_skill");
    expect(opened).toContain("inputSchema");
    expect(opened).toContain("source");
    expect(opened).toContain("Run it with toolbox run");
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("control characters in a toolbox target reach fx ask's progress rows as visible text", async () => {
    const root = createRoot();
    // A window title, a bell, and a clear screen, as a model could send.
    const active = start([
      fakeGatewayToolCall("open_escape", "toolbox", { open: "probe\u001b]0;owned\u0007\u001b[2J" }),
      fakeGatewayFinalText("TOOLBOX_ESCAPE_DONE"),
    ]);
    const result = await runFx(["ask", "--auto", "--no-save", "Open it."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stderr).toContain("probe");
    expect(result.stderr).not.toContain("\u001b");
    expect(result.stderr).not.toContain("\u0007");
  }, 40_000);

  // A person never sees the toolbox: each row says what the call searches,
  // lists, or opens, in words they know.
  test("fx ask's progress rows name what a toolbox search, list, or open does, never the toolbox", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("search_all", "toolbox", { search: "review" }),
      fakeGatewayToolCall("search_server", "toolbox", { search: "echo", server: "fixture" }),
      fakeGatewayToolCall("list_server", "toolbox", { search: "", server: "fixture" }),
      fakeGatewayToolCall("open_server", "toolbox", { open: "fixture" }),
      fakeGatewayToolCall("open_builtin", "toolbox", { open: "monitor" }),
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo-review" }),
      fakeGatewayToolCall("open_skill_file", "toolbox", { open: "demo-review", resource: "SKILL.md" }),
      fakeGatewayFinalText("TOOLBOX_WORDS_DONE"),
    ]);
    const result = await runFx(["ask", "--auto", "--no-save", "Look around."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const rows = result.stderr.split("\n").filter((line) => line.trim().length > 0);
    expect(rows).toEqual([
      "Searching skills and tools for review",
      "Searching fixture's tools for echo",
      "Listing Fixture tools",
      "Listing Fixture tools",
      "Loading monitor tool",
      "Loading skill demo-review",
      "Loading skill demo-review",
    ]);
    expect(result.stderr.toLowerCase()).not.toContain("toolbox");
  }, 40_000);

  // A person never sees an MCP tool's alias: each row names the tool's
  // server and its own name, as the TUI's rows do. JSON keeps the alias.
  test("fx ask's progress rows name an MCP tool by its server and name, never its alias", async () => {
    const root = createRoot();
    const steps = () => [
      fakeGatewayToolCall("open_mcp", "toolbox", { open: MCP_TOOL }),
      fakeGatewayToolCall("run_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
      fakeGatewayToolCall("direct_mcp", MCP_TOOL, { text: "direct" }),
      fakeGatewayFinalText("TOOLBOX_MCP_WORDS_DONE"),
    ];
    const active = start(steps());
    const result = await runFx(["ask", "--auto", "--no-save", "Echo hello."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const rows = result.stderr.split("\n").filter((line) => line.trim().length > 0);
    expect(rows).toEqual(["Loading Fixture echo tool", "Using Fixture to echo", "Using Fixture to echo"]);
    expect(result.stderr).not.toContain("mcp_");

    active.stop();
    const json = start(steps());
    const jsonResult = await runFx(["ask", "--json", "--auto", "--no-save", "Echo hello."], {
      cwd: root.workspace,
      env: env(root, json),
      timeoutMs: 30_000,
    });
    expect(jsonResult.code).toBe(0);
    expect(jsonResult.stdout).toContain(`"${MCP_TOOL}"`);
    expect(jsonResult.stdout).not.toContain("Fixture to echo");
  }, 60_000);

  test("fx ask names an MCP tool it could not ask to run in words", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("run_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
      fakeGatewayFinalText("TOOLBOX_MCP_BLOCKED_DONE"),
    ]);
    const result = await runFx(["ask", "--no-save", "Echo hello."], {
      cwd: root.workspace,
      env: { ...env(root, active), FX_PERMISSION_MODE: "ask" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("fx ask: blocked action: Using Fixture to echo\n");
    expect(result.stderr).not.toContain("mcp_");
    expect(existsSync(root.wireLogPath) ? wireCalls(root.wireLogPath) : []).toEqual([]);
  }, 40_000);

  test("install_skill's git gets none of the fx mcp call access an outer fx's command gave this fx", async () => {
    const root = createRoot();
    // An outer fx's command started this fx, so fx's own environment holds that command's access to the outer chat.
    const outer = { FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "ab".repeat(32) };
    const bin = join(root.root, "bin");
    mkdirSync(bin, { recursive: true });
    const seenPath = join(root.root, "git-seen.txt");
    writeFileSync(
      join(bin, "git"),
      `#!/bin/sh\nprintf 'git socket=%s token=%s end\\n' "$FX_MCP_CALL_SOCKET" "$FX_MCP_CALL_TOKEN" > '${seenPath}'\nexit 1\n`,
      { mode: 0o755 },
    );
    const active = start([
      fakeGatewayToolCall("run_builtin", "toolbox", { run: "install_skill", arguments: { source: "example/skills" } }),
      fakeGatewayFinalText("TOOLBOX_GIT_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Install the skill."], {
      cwd: root.workspace,
      env: { ...env(root, active), ...outer, PATH: `${bin}:${process.env.PATH ?? ""}` },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(readFileSync(seenPath, "utf8")).toBe("git socket= token= end\n");
  }, 40_000);

  function setupSkillSourceFixture(root: Root) {
    const cwd = join(root.workspace, "sub");
    const bin = join(root.root, "bin");
    const gitLogPath = join(root.root, "git.log");
    const skillsDir = join(root.home, ".fx", "skills");
    const extPath = makeSkillFixtureRoot("1-", "/tmp");
    cleanupRoots.push(extPath);
    mkdirSync(cwd, { recursive: true });
    mkdirSync(bin, { recursive: true });
    writeFileSync(gitLogPath, "");

    const plant = (dir: string, name: string, marker: string) => {
      mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: fixture ${marker}\n---\n\n${marker}\n`);
    };

    plant(join(cwd, "owner", "repo"), "my-skill", "FROM_OWNER_REPO");
    plant(join(cwd, "https:", "example.com", "owner", "repo"), "ex-skill", "FROM_HTTPS_EXAMPLE");
    plant(join(cwd, "evil-skills.sh", "owner", "repo"), "evil-sh-skill", "FROM_EVIL_SKILLS_SH");
    plant(join(cwd, "foo", "skills.sh", "owner", "repo"), "foo-sh-skill", "FROM_FOO_SKILLS_SH");
    plant(join(cwd, "httpfoo", "bar"), "httpfoo-skill", "FROM_HTTPFOO");
    plant(join(cwd, "git@foo"), "git-foo-skill", "FROM_GIT_FOO");
    plant(join(cwd, "git@a", "b:c"), "git-abc-skill", "FROM_GIT_ABC");
    plant(join(cwd, "git@github.com:owner", "repo"), "git-ssh-skill", "FROM_GIT_SSH");
    plant(join(cwd, "skills.sh", "a", "b"), "local-sh-skill", "FROM_LOCAL_SKILLS_SH");
    plant(join(root.workspace, "sibling"), "sibling-skill", "FROM_SIBLING");
    plant(extPath, "ext-skill", "FROM_EXT_TMP");
    plant(join(root.home, "home-skill"), "home-skill", "FROM_HOME_SKILL");

    for (const tool of ["git", "npx", "bunx"]) {
      writeFileSync(
        join(bin, tool),
        tool === "git"
          ? `#!/bin/sh\nprintf '%s\\n' "$*" >> '${gitLogPath}'\nexit 1\n`
          : `#!/bin/sh\nprintf 'UNEXPECTED:%s %s\\n' '${tool}' "$*" >> '${gitLogPath}'\nexit 1\n`,
        { mode: 0o755 },
      );
    }

    const baseline = new Set(readdirSync(skillsDir).filter((name) => !name.startsWith(".")));
    const snapshot = () => {
      const added = readdirSync(skillsDir)
        .filter((name) => !name.startsWith(".") && !baseline.has(name))
        .sort()
        .map((name) => {
          const text = existsSync(join(skillsDir, name, "SKILL.md"))
            ? readFileSync(join(skillsDir, name, "SKILL.md"), "utf8")
            : "";
          const match = text.match(/FROM_[A-Z_]+/);
          return `${name}:${match ? match[0] : "?"}`;
        });
      const git = readFileSync(gitLogPath, "utf8").trim().split("\n").filter(Boolean);
      return { added, git };
    };
    const reset = () => {
      for (const name of readdirSync(skillsDir)) {
        if (!name.startsWith(".") && !baseline.has(name)) {
          rmSync(join(skillsDir, name), { recursive: true, force: true });
        }
      }
      writeFileSync(gitLogPath, "");
    };
    return { cwd, bin, extPath, snapshot, reset };
  }

  test("install_skill resolves only explicit local paths and routes remote sources through git", async () => {
    const root = createRoot();
    const tracePath = join(root.root, "trace.log");
    const fx = setupSkillSourceFixture(root);

    type Case = {
      source: string;
      expectAdded?: string[];
      expectGit?: string;
      forbidGit?: string;
      noGit?: boolean;
    };
    const extUrlPath = fx.extPath.startsWith("/private/tmp/") ? fx.extPath.slice("/private".length) : fx.extPath;
    const cases: Case[] = [
      { source: "owner/repo", expectGit: "https://github.com/owner/repo.git" },
      { source: "https://example.com/owner/repo" },
      { source: "https://skills.sh/owner/repo/my-skill" },
      { source: "https://evil-skills.sh/owner/repo", forbidGit: "github.com/owner/repo" },
      { source: "evil-skills.sh/owner/repo", forbidGit: "github.com/owner/repo" },
      { source: "foo/skills.sh/owner/repo", forbidGit: "github.com/owner/repo" },
      { source: "npx skills add owner/repo" },
      { source: "httpfoo/bar", expectGit: "https://github.com/httpfoo/bar.git" },
      { source: "git@github.com:owner/repo" },
      { source: "git@foo", noGit: true },
      { source: "git@foo\u0000:bar", noGit: true },
      { source: "git@a/b:c", noGit: true },
      { source: "https://skills.sh/git@host:a/b", noGit: true },
      { source: "https://skills.sh/../sibling", noGit: true },
      { source: `https://skills.sh/${extUrlPath}p`, noGit: true },
      { source: "./missing", noGit: true },
      { source: "./owner/repo", expectAdded: ["repo:FROM_OWNER_REPO"], noGit: true },
      { source: "./skills.sh/a/b", expectAdded: ["b:FROM_LOCAL_SKILLS_SH"], noGit: true },
      { source: join(fx.cwd, "owner", "repo"), expectAdded: ["repo:FROM_OWNER_REPO"], noGit: true },
      { source: "~/home-skill", expectAdded: ["home-skill:FROM_HOME_SKILL"], noGit: true },
    ];

    const violations: string[] = [];
    const record = (c: Case) => {
      const { added, git } = fx.snapshot();
      const gitJoined = git.join(" | ");
      if (gitJoined.includes("UNEXPECTED:")) violations.push(`${c.source}: ran ${gitJoined}`);
      if (c.expectAdded) {
        if (JSON.stringify(added) !== JSON.stringify(c.expectAdded)) {
          violations.push(`${c.source}: expected added=${JSON.stringify(c.expectAdded)}, got ${JSON.stringify(added)}`);
        }
      } else if (added.length > 0) {
        violations.push(`${c.source}: copied locally ${JSON.stringify(added)}`);
      }
      if (c.expectGit && !gitJoined.includes(c.expectGit)) {
        violations.push(`${c.source}: expected git containing ${c.expectGit}, got ${JSON.stringify(gitJoined)}`);
      }
      if (c.forbidGit && gitJoined.includes(c.forbidGit)) {
        violations.push(`${c.source}: git matched forbidden ${c.forbidGit} in ${JSON.stringify(gitJoined)}`);
      }
      if (c.noGit && git.length > 0) {
        violations.push(`${c.source}: unexpected git call ${JSON.stringify(gitJoined)}`);
      }
      fx.reset();
    };

    const steps: Array<() => Response> = cases.map((c, index) => () => {
      if (index > 0) record(cases[index - 1]!);
      return fakeGatewayToolCall(`install_src_${index}`, "toolbox", {
        run: "install_skill",
        arguments: { source: c.source },
      });
    });
    steps.push(() => {
      record(cases[cases.length - 1]!);
      return fakeGatewayFinalText("SKILL_SOURCE_CASES_DONE");
    });

    const active = start(steps);
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run each skill install."], {
      cwd: fx.cwd,
      env: {
        ...env(root, active),
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TRACE_LOG: tracePath,
        FX_TEST_GATEWAY_MODELS_URL: `${active.baseUrl}/coding-agent/v1/models`,
        PATH: `${fx.bin}:/usr/bin:/bin`,
      },
      timeoutMs: 60_000,
    });

    expect({ code: result.code, stderr: result.stderr, tracePath }).toMatchObject({ code: 0, tracePath });
    expect(result.stdout).toContain("SKILL_SOURCE_CASES_DONE");
    expect({ violations, tracePath }).toEqual({ violations: [], tracePath });
  }, 90_000);

  test("install_skill keeps remote and explicit local sources separate across deterministic generated inputs", async () => {
    const root = createRoot();
    const tracePath = join(root.root, "trace-fuzz.log");
    const fx = setupSkillSourceFixture(root);

    let state = 0x2468ace1 >>> 0;
    const nextInt = (max: number) => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) % max;
    };
    const pick = <T,>(items: readonly T[]): T => items[nextInt(items.length)]!;

    const cmdPrefixes = ["", "", "", "npx skills add "] as const;
    const heads = [
      "",
      "./",
      "../",
      "~/",
      "~",
      "//",
      "skills.sh",
      "https://skills.sh",
      "https://example.com",
      "httpfoo",
      "git@foo",
      "git@a/b:c",
      "owner",
      "repo",
    ] as const;
    const remoteSegments = ["owner", "repo", "httpfoo", "bar", "git@foo", "git@a/b:c", "skills.sh", "sibling", "home-skill", "..", "."] as const;
    const localSegments = ["owner", "repo", "httpfoo", "bar", "skills.sh", "sibling", "home-skill", "missing"] as const;
    const joiners = ["/", "/", "//"] as const;

    const generated: Array<{ source: string; explicitLocal: boolean }> = [];
    const seen = new Set<string>();
    while (generated.length < 30) {
      const cmd = pick(cmdPrefixes);
      const head = pick(heads);
      const count = 1 + nextInt(2);
      const isLocalHead = head === "./" || head === "../" || head === "~/" || head === "~" || head === "//";
      const pool = isLocalHead ? localSegments : remoteSegments;
      const parts: string[] = [];
      for (let i = 0; i < count; i++) parts.push(pick(pool));
      let body: string;
      if (head === "") {
        body = parts.join(pick(joiners));
      } else if (head.endsWith("/")) {
        body = head + parts.join("/");
      } else if (head === "~") {
        body = `~/${parts[0]!}`;
      } else if (head === "git@foo" || head === "git@a/b:c") {
        body = count === 1 ? head : `${head}/${parts[0]!}`;
      } else {
        body = head + pick(joiners) + parts.join(pick(joiners));
      }
      if (body === "." || body === ".." || body === "~" || body.startsWith("~/..")) continue;
      const source = `${cmd}${body}`;
      if (seen.has(source)) continue;
      seen.add(source);
      const explicitLocal = /^(?:\.\.?\/|~\/|\/)/.test(body);
      generated.push({ source, explicitLocal });
    }

    const violations: string[] = [];
    const record = (entry: { source: string; explicitLocal: boolean }) => {
      const { added, git } = fx.snapshot();
      const gitJoined = git.join(" | ");
      if (gitJoined.includes("UNEXPECTED:")) violations.push(`${entry.source}: ran ${gitJoined}`);
      if (entry.explicitLocal) {
        if (git.length > 0) violations.push(`${entry.source}: explicit local invoked git (${gitJoined})`);
      } else if (added.length > 0) {
        violations.push(`${entry.source}: remote-shaped installed locally (${JSON.stringify(added)})`);
      }
      fx.reset();
    };

    const steps: Array<() => Response> = generated.map((entry, index) => () => {
      if (index > 0) record(generated[index - 1]!);
      return fakeGatewayToolCall(`fuzz_src_${index}`, "toolbox", {
        run: "install_skill",
        arguments: { source: entry.source },
      });
    });
    steps.push(() => {
      record(generated[generated.length - 1]!);
      return fakeGatewayFinalText("SKILL_SOURCE_FUZZ_DONE");
    });

    const active = start(steps);
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run generated skill installs."], {
      cwd: fx.cwd,
      env: {
        ...env(root, active),
        FX_PERMISSION_MODE: "full-access",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TRACE_LOG: tracePath,
        FX_TEST_GATEWAY_MODELS_URL: `${active.baseUrl}/coding-agent/v1/models`,
        PATH: `${fx.bin}:/usr/bin:/bin`,
      },
      timeoutMs: 60_000,
    });

    expect({ code: result.code, stderr: result.stderr, tracePath }).toMatchObject({ code: 0, tracePath });
    expect(result.stdout).toContain("SKILL_SOURCE_FUZZ_DONE");
    expect({ violations, tracePath }).toEqual({ violations: [], tracePath });
  }, 90_000);

  type CloneTraceStage = "entropy" | "resolve" | "open" | "create" | "cleanup";

  type CloneTraceEvent =
    | { kind: "ready"; owned: boolean; mode: "none" | "0700"; path: string }
    | { kind: "removed"; owned: boolean; path: string }
    | { kind: "failed"; stage: CloneTraceStage; err: string; path: string }
    | { kind: "malformed"; raw: string };

  type CloneGitCall = {
    argc: number;
    cmd: string;
    isLink: boolean;
    isDir: boolean;
    isEmpty: boolean;
    mode: string;
    url: string;
    dest: string;
  };

  const CLONE_TMP_KINDS = [
    "custom", "nested", "space", "symlink", "chained-symlink",
    "trailing-slash", "missing", "file", "relative", "unset",
  ] as const;
  type CloneTmpKind = (typeof CLONE_TMP_KINDS)[number];
  type CloneStepSpec = { source: string; expectInvalid?: boolean; expectInstalledRepo?: string };

  const CLONE_LEAF_RE = /^fx-skill-install-[0-9a-f]{32}$/;
  const CLONE_INVALID_SOURCES = ["git@foo", "git@a/b:c", "git@host:", "git@:r"] as const;

  function parseSkillsCloneTrace(text: string): { events: CloneTraceEvent[]; rawLines: string[] } {
    const events: CloneTraceEvent[] = [];
    const rawLines: string[] = [];
    for (const line of text.split("\n")) {
      const m = /^-?\d+ \[skills\] clone temp dir /.exec(line);
      if (!m) continue;
      rawLines.push(line);
      const body = line.slice(m[0].length);
      const pathIdx = body.indexOf(" path=");
      if (pathIdx >= 0) {
        const head = body.slice(0, pathIdx);
        const path = body.slice(pathIdx + 6);
        const ready = /^ready owned=(true|false) mode=(none|0700)$/.exec(head);
        if (ready) {
          events.push({ kind: "ready", owned: ready[1] === "true", mode: ready[2] as "none" | "0700", path });
          continue;
        }
        const removed = /^removed owned=(true|false)$/.exec(head);
        if (removed) {
          events.push({ kind: "removed", owned: removed[1] === "true", path });
          continue;
        }
        const failed = /^failed stage=(entropy|resolve|open|create|cleanup) err=(\S+)$/.exec(head);
        if (failed) {
          events.push({ kind: "failed", stage: failed[1] as CloneTraceStage, err: failed[2]!, path });
          continue;
        }
      }
      events.push({ kind: "malformed", raw: line });
    }
    return { events, rawLines };
  }

  const safeFs = <T,>(fn: () => T): T | null => {
    try { return fn(); } catch { return null; }
  };
  const safeLstat = (target: string) => safeFs(() => lstatSync(target));
  const readOpt = (target: string) => safeFs(() => readFileSync(target, "utf8"));
  const readdirOpt = (target: string) => safeFs(() => readdirSync(target).sort());

  function isPathAbsent(target: string): boolean {
    try {
      lstatSync(target);
      return false;
    } catch (err) {
      return (err as NodeJS.ErrnoException).code === "ENOENT";
    }
  }

  function isValidCloneMode(modeStr: string, parentDir: string | null): boolean {
    if (!/^[0-7]{3,4}$/.test(modeStr)) return false;
    const mode = Number.parseInt(modeStr, 8);
    if (mode === 0o0700) return true;
    const parentStat = parentDir ? safeLstat(parentDir) : null;
    return mode === 0o2700 && parentStat !== null && (parentStat.mode & 0o2000) !== 0;
  }

  function writeFakeCloneGit(binDir: string, gitLogPath: string) {
    mkdirSync(binDir, { recursive: true });
    writeFileSync(gitLogPath, "");
    const escapedLog = gitLogPath.replaceAll("'", "'\\''");
    const mkNested = 'mkdir -p "$dest/.git/objects" && : > "$dest/.git/objects/pack"';
    const script = [
      "#!/bin/sh",
      'cmd="$1 $2 $3"',
      'url="$4"',
      'dest="$5"',
      'is_link=0; [ -L "$dest" ] && is_link=1',
      'is_dir=0; [ -d "$dest" ] && is_dir=1',
      'if [ "$is_dir" = "1" ] && out="$(ls -A "$dest" 2>/dev/null)" && [ -z "$out" ]; then',
      "  is_empty=1",
      "else",
      "  is_empty=0",
      "fi",
      'if [ "$is_dir" = "1" ] || [ -e "$dest" ] || [ -L "$dest" ]; then',
      "  if ! mode=\"$(stat -c '%a' \"$dest\" 2>/dev/null)\"; then",
      "    mode=\"$(stat -f '%Lp' \"$dest\" 2>/dev/null)\" || mode=missing",
      "  fi",
      "else",
      "  mode=missing",
      "fi",
      "printf '%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \\",
      `  "$#" "$cmd" "$is_link" "$is_dir" "$is_empty" "$mode" "$url" "$dest" >> '${escapedLog}'`,
      'case "$url" in',
      `  *ok-repo*) ${mkNested}`,
      "    printf -- '---\\nname: cloned-skill\\ndescription: fixture\\n---\\n\\nbody\\n' > \"$dest/SKILL.md\"",
      "    exit 0 ;;",
      '  *rm-fail-repo*) rm -rf "$dest"; exit 1 ;;',
      `  *) ${mkNested}; printf 'scratch\\n' > "$dest/scratch"; exit 1 ;;`,
      "esac",
      "",
    ].join("\n");
    writeFileSync(join(binDir, "git"), script, { mode: 0o755 });
  }

  function readCloneGitCalls(gitLogPath: string): CloneGitCall[] {
    const raw = readOpt(gitLogPath);
    if (!raw) return [];
    const lines = (raw.endsWith("\n") ? raw.slice(0, -1) : raw).split("\n").filter((line) => line.length > 0);
    return lines.map((line) => {
      const p = line.split("\t");
      return {
        argc: Number(p[0]),
        cmd: p[1] ?? "",
        isLink: p[2] === "1",
        isDir: p[3] === "1",
        isEmpty: p[4] === "1",
        mode: p[5] ?? "",
        url: p[6] ?? "",
        dest: p.slice(7).join("\t"),
      };
    });
  }

  function setupCloneTmpVariant(root: Root, kind: CloneTmpKind, tag: string) {
    const dirSub: Partial<Record<CloneTmpKind, string>> = {
      custom: `tmp-${tag}`,
      nested: join(`n-${tag}`, "deep"),
      space: `clone tmp owned=true ${tag}`,
      symlink: `real-${tag}`,
      "chained-symlink": `creal-${tag}`,
      "trailing-slash": `slash-${tag}`,
    };
    const [sibDir, sibFile, sibLink, sibDangling] = ["dir", "file", "link", "dangling"].map((k) => `sib-${k}-${tag}`);
    const plantedNames = [sibDir!, sibFile!, sibLink!, sibDangling!].sort();
    const extTarget = join(root.root, `ext-${tag}`);
    const extFile = join(extTarget, "keep.txt");
    const danglingTarget = join(root.root, `dangling-target-${tag}`);
    const [dirBody, fileBody, extBody, relBody] = ["dir", "file", "ext", "rel"].map((k) => `${k}-${tag}\n`);

    let tmpDirEnv: string | undefined;
    let ownedDir: string | null = null;
    let expectedBase: string | null = null;
    let expectedFailStage: "resolve" | "open" | null = null;
    let expectedFailPath: string | null = null;
    let symlinkEnvPath: string | null = null;
    let missingPath: string | null = null;
    let filePath: string | null = null;
    let relativeDir: string | null = null;

    if (dirSub[kind]) {
      ownedDir = join(root.root, dirSub[kind]!);
      mkdirSync(ownedDir, { recursive: true });
      expectedBase = realpathSync(ownedDir);
      if (kind === "symlink" || kind === "chained-symlink") {
        let target = ownedDir;
        if (kind === "chained-symlink") {
          target = join(root.root, `cmid-${tag}`);
          symlinkSync(ownedDir, target);
        }
        symlinkEnvPath = join(root.root, `link-${tag}`);
        symlinkSync(target, symlinkEnvPath);
        tmpDirEnv = symlinkEnvPath;
      } else {
        tmpDirEnv = kind === "trailing-slash" ? `${ownedDir}/` : ownedDir;
      }
      mkdirSync(extTarget, { recursive: true });
      writeFileSync(extFile, extBody!);
      mkdirSync(join(ownedDir, sibDir!), { recursive: true });
      writeFileSync(join(ownedDir, sibDir!, "keep.txt"), dirBody!);
      writeFileSync(join(ownedDir, sibFile!), fileBody!);
      symlinkSync(extTarget, join(ownedDir, sibLink!));
      symlinkSync(danglingTarget, join(ownedDir, sibDangling!));
    } else if (kind === "missing") {
      missingPath = join(root.root, `missing-${tag}`);
      tmpDirEnv = missingPath;
      expectedFailStage = "resolve";
      expectedFailPath = missingPath;
    } else if (kind === "file") {
      filePath = join(root.root, `file-${tag}`);
      writeFileSync(filePath, fileBody!);
      tmpDirEnv = filePath;
      expectedFailStage = "open";
      expectedFailPath = realpathSync(filePath);
    } else if (kind === "relative") {
      tmpDirEnv = "relative/tmp";
      relativeDir = join(root.workspace, "relative", "tmp");
      mkdirSync(relativeDir, { recursive: true });
      writeFileSync(join(relativeDir, "keep.txt"), relBody!);
      expectedBase = realpathSync("/tmp");
    } else {
      expectedBase = realpathSync("/tmp");
    }

    const checkState = (fail: (msg: string) => void) => {
      const checkFile = (p: string, want: string, desc: string) => {
        if (!safeLstat(p)?.isFile() || readOpt(p) !== want) fail(`${desc} altered`);
      };
      const checkLink = (p: string, want: string, desc: string) => {
        if (!safeLstat(p)?.isSymbolicLink() || safeFs(() => readlinkSync(p)) !== want) fail(`${desc} altered`);
      };
      if (ownedDir) {
        const entries = readdirOpt(ownedDir);
        if (JSON.stringify(entries) !== JSON.stringify(plantedNames)) {
          fail(`entries=${JSON.stringify(entries)} expected=${JSON.stringify(plantedNames)}`);
        }
        if (!safeLstat(join(ownedDir, sibDir!))?.isDirectory()) fail("sibling dir altered");
        checkFile(join(ownedDir, sibDir!, "keep.txt"), dirBody!, "sibling dir sentinel");
        checkFile(join(ownedDir, sibFile!), fileBody!, "sibling file sentinel");
        checkLink(join(ownedDir, sibLink!), extTarget, "sibling symlink");
        checkFile(extFile, extBody!, "sibling symlink target");
        checkLink(join(ownedDir, sibDangling!), danglingTarget, "dangling sibling symlink");
      }
      if (symlinkEnvPath) {
        const link = symlinkEnvPath;
        if (!safeLstat(link)?.isSymbolicLink() || safeFs(() => realpathSync(link)) !== expectedBase) {
          fail("TMPDIR symlink altered");
        }
      }
      if (missingPath && !isPathAbsent(missingPath)) fail("missing TMPDIR was created");
      if (filePath) checkFile(filePath, fileBody!, "file TMPDIR");
      if (relativeDir) {
        const relEntries = readdirOpt(relativeDir);
        if (JSON.stringify(relEntries) !== JSON.stringify(["keep.txt"])) fail("relative TMPDIR entries altered");
        checkFile(join(relativeDir, "keep.txt"), relBody!, "relative TMPDIR sentinel");
      }
    };

    return { tmpDirEnv, expectedBase, expectedFailStage, expectedFailPath, checkState };
  }

  async function runCloneTempBatch(
    kind: CloneTmpKind,
    tag: string,
    specs: readonly CloneStepSpec[],
    seen: Set<string>,
    gitSeen: Set<string>,
  ) {
    const root = createRoot();
    const tracePath = join(root.root, `trace-${tag}.log`);
    const binDir = join(root.root, "bin");
    const gitLogPath = join(root.root, "git.log");
    const skillsDir = join(root.home, ".fx", "skills");
    writeFakeCloneGit(binDir, gitLogPath);
    const variant = setupCloneTmpVariant(root, kind, tag);
    const expectedSkills = new Set(readdirOpt(skillsDir) ?? []);
    const isOk = (s: CloneStepSpec) =>
      !s.expectInvalid && variant.expectedFailStage === null && Boolean(s.expectInstalledRepo);

    const violations: string[] = [];
    const live = new Set<string>();
    let prevGitCount = 0;
    let prevEventCount = 0;

    const verifyStep = (index: number) => {
      const spec = specs[index]!;
      const label = `${kind}[${index}](${spec.source})`;
      const fail = (msg: string) => violations.push(`${label}: ${msg}`);

      const allGit = readCloneGitCalls(gitLogPath);
      const stepGit = allGit.slice(prevGitCount);
      prevGitCount = allGit.length;

      const parsed = parseSkillsCloneTrace(readOpt(tracePath) ?? "");
      const stepEvents = parsed.events.slice(prevEventCount);
      prevEventCount = parsed.events.length;

      const ready: Array<Extract<CloneTraceEvent, { kind: "ready" }>> = [];
      const removed: Array<Extract<CloneTraceEvent, { kind: "removed" }>> = [];
      const failedEvs: Array<Extract<CloneTraceEvent, { kind: "failed" }>> = [];

      for (const ev of stepEvents) {
        if (ev.kind === "malformed") {
          fail(`malformed trace line ${ev.raw}`);
        } else if (ev.kind === "ready") {
          ready.push(ev);
          if (!ev.owned) fail(`ready owned=false path=${ev.path}`);
          if (ev.mode !== "0700") fail(`ready mode=${ev.mode} path=${ev.path}`);
          if (live.has(ev.path)) fail(`ready while live path=${ev.path}`);
          if (seen.has(ev.path)) fail(`duplicate ready path=${ev.path}`);
          if (variant.expectedBase !== null && dirname(ev.path) !== variant.expectedBase) {
            fail(`ready dirname=${dirname(ev.path)} expected=${variant.expectedBase}`);
          }
          if (!CLONE_LEAF_RE.test(basename(ev.path))) fail(`ready leaf=${basename(ev.path)} not random hex`);
          live.add(ev.path);
          seen.add(ev.path);
        } else if (ev.kind === "removed") {
          removed.push(ev);
          if (!ev.owned) fail(`removed owned=false path=${ev.path}`);
          if (!live.has(ev.path)) fail(`removed without live ready path=${ev.path}`);
          live.delete(ev.path);
        } else {
          failedEvs.push(ev);
          if (ev.stage === "cleanup") fail(`unexpected cleanup failure ${ev.err}`);
        }
      }

      if (live.size > 0) {
        fail(`unclosed live temp dirs ${JSON.stringify([...live])}`);
        live.clear();
      }

      if (spec.expectInvalid) {
        if (stepEvents.length !== 0) fail(`expected 0 trace events, got ${stepEvents.length}`);
        if (stepGit.length !== 0) fail(`expected 0 git calls, got ${stepGit.length}`);
      } else if (variant.expectedFailStage !== null) {
        if (stepGit.length !== 0) fail(`expected 0 git calls on bad TMPDIR, got ${stepGit.length}`);
        if (ready.length !== 0 || removed.length !== 0) fail("expected 0 ready/removed on bad TMPDIR");
        if (failedEvs.length !== 1) {
          const stages = failedEvs.map((ev) => `${ev.stage}:${ev.err}`);
          fail(`expected 1 failed event, got ${JSON.stringify(stages)}`);
        } else {
          if (failedEvs[0]!.stage !== variant.expectedFailStage) {
            fail(`expected stage=${variant.expectedFailStage}, got ${failedEvs[0]!.stage}`);
          }
          if (failedEvs[0]!.path !== variant.expectedFailPath) {
            fail(`failed path=${failedEvs[0]!.path} expected=${variant.expectedFailPath}`);
          }
        }
      } else {
        if (failedEvs.length !== 0) fail(`expected 0 failed events, got ${failedEvs.length}`);
        if (stepGit.length !== 1) {
          fail(`expected 1 git call, got ${stepGit.length}`);
        } else {
          const call = stepGit[0]!;
          if (gitSeen.has(call.dest)) fail(`duplicate git dest=${call.dest}`);
          gitSeen.add(call.dest);
          if (call.argc !== 5) fail(`git argc=${call.argc} expected=5`);
          if (call.cmd !== "clone --depth 1") fail(`git cmd=${JSON.stringify(call.cmd)}`);
          if (call.isLink) fail(`git dest is symlink path=${call.dest}`);
          if (!call.isDir) fail(`git dest not pre-created dir path=${call.dest}`);
          if (!call.isEmpty) fail(`git dest not empty path=${call.dest}`);
          if (!isValidCloneMode(call.mode, variant.expectedBase)) fail(`git dest mode=${call.mode} expected=700`);
          if (dirname(call.dest) !== variant.expectedBase) {
            fail(`git dest dirname=${dirname(call.dest)} expected=${variant.expectedBase}`);
          }
          if (!CLONE_LEAF_RE.test(basename(call.dest))) fail(`git dest leaf=${basename(call.dest)} not random hex`);
          if (!isPathAbsent(call.dest)) fail(`git dest still exists after return path=${call.dest}`);
          if (ready.length !== 1 || removed.length !== 1) {
            fail(`expected 1 ready + 1 removed, got ${ready.length}/${removed.length}`);
          } else if (ready[0]!.path !== call.dest || removed[0]!.path !== call.dest) {
            fail(`trace path mismatch git=${call.dest}`);
          }
        }
      }

      if (isOk(spec)) {
        const repo = spec.expectInstalledRepo!;
        expectedSkills.add(repo);
        const installed = join(skillsDir, repo, "SKILL.md");
        if (!safeLstat(installed)?.isFile() || !readOpt(installed)?.includes("cloned-skill")) {
          fail(`missing installed skill at ${installed}`);
        }
      }
      const curSkills = readdirOpt(skillsDir);
      const wantSkills = [...expectedSkills].sort();
      if (JSON.stringify(curSkills) !== JSON.stringify(wantSkills)) {
        fail(`skills=${JSON.stringify(curSkills)} expected=${JSON.stringify(wantSkills)}`);
      }

      variant.checkState(fail);
    };

    const callIds = specs.map((_, i) => `clone_${tag}_${i}`);
    const steps: Array<() => Response> = specs.map((spec, index) => () => {
      if (index > 0) verifyStep(index - 1);
      return fakeGatewayToolCall(callIds[index]!, "toolbox", {
        run: "install_skill",
        arguments: { source: spec.source },
      });
    });
    steps.push(() => {
      verifyStep(specs.length - 1);
      return fakeGatewayFinalText(`CLONE_DONE_${tag}`);
    });

    const active = start(steps);
    let result: Awaited<ReturnType<typeof runFx>>;
    const prevUmask = process.umask(0o000);
    try {
      result = await runFx(["ask", "--json", "--full-access", "--no-save", "Install skills."], {
        cwd: root.workspace,
        env: {
          ...env(root, active),
          FX_PERMISSION_MODE: "full-access",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "skills",
          FX_TEST_GATEWAY_MODELS_URL: `${active.baseUrl}/coding-agent/v1/models`,
          PATH: `${binDir}:/usr/bin:/bin`,
          TMPDIR: variant.tmpDirEnv,
        },
        timeoutMs: 60_000,
      });
    } finally {
      process.umask(prevUmask);
      active.stop();
      gateway = null;
    }

    const raws = modelRequests(active);
    for (let i = 0; i < specs.length; i++) {
      const spec = specs[i]!;
      if (isOk(spec)) continue;
      const req = raws[i + 1];
      const rawOut = req ? toolResultText(body(req), callIds[i]!) : "";
      const out = rawOut ? (safeFs(() => JSON.parse(rawOut)) as { type?: unknown } | null) : null;
      const text = req ? resultValue(body(req), callIds[i]!) : "";
      if (out?.type !== "error-text") {
        violations.push(`${kind}[${i}]: expected error-text result, got ${JSON.stringify(rawOut)}`);
      }
      if (spec.expectInvalid && !text.includes("InvalidSkillInstallSource")) {
        violations.push(`${kind}[${i}]: expected InvalidSkillInstallSource, got ${JSON.stringify(text)}`);
      }
    }

    const finalGit = readCloneGitCalls(gitLogPath).length;
    if (finalGit !== prevGitCount) {
      violations.push(`${kind}: extra shutdown git calls (${finalGit} vs ${prevGitCount})`);
    }
    const finalTrace = parseSkillsCloneTrace(readOpt(tracePath) ?? "");
    if (finalTrace.events.length !== prevEventCount) {
      violations.push(`${kind}: extra shutdown trace events (${finalTrace.events.length} vs ${prevEventCount})`);
    }

    const done = result.stdout.includes(`CLONE_DONE_${tag}`);
    const failed = result.code !== 0 || !done || violations.length > 0;
    const extra = failed ? { stderr: result.stderr, tracePath, traceLines: finalTrace.rawLines.slice(0, 24) } : {};
    expect({ code: result.code, done, violations, ...extra }).toEqual({ code: 0, done: true, violations: [] });
  }

  test("install_skill clone temp dir uses private TMPDIR and preserves siblings", async () => {
    const cases: ReadonlyArray<{ kind: CloneTmpKind; specs: readonly CloneStepSpec[] }> = [
      {
        kind: "custom",
        specs: [
          { source: "owner/ok-repo", expectInstalledRepo: "ok-repo" },
          { source: "owner/fail-repo" },
          { source: "owner/rm-fail-repo" },
          ...CLONE_INVALID_SOURCES.map((source) => ({ source, expectInvalid: true })),
        ],
      },
      { kind: "symlink", specs: [{ source: "owner/ok-repo", expectInstalledRepo: "ok-repo" }] },
      { kind: "space", specs: [{ source: "owner/ok-repo", expectInstalledRepo: "ok-repo" }] },
      { kind: "missing", specs: [{ source: "git@foo", expectInvalid: true }, { source: "owner/ok-repo" }] },
      { kind: "file", specs: [{ source: "owner/ok-repo" }] },
      { kind: "relative", specs: [{ source: "owner/fail-repo" }] },
      { kind: "unset", specs: [{ source: "owner/fail-repo" }] },
    ];
    const seen = new Set<string>();
    const gitSeen = new Set<string>();
    for (let i = 0; i < cases.length; i++) {
      await runCloneTempBatch(cases[i]!.kind, `b${i}`, cases[i]!.specs, seen, gitSeen);
    }
  }, 120_000);

  test("install_skill clone temp dir seeded fuzz preserves siblings and trace order", async () => {
    let state = 0x4b1d9c37 >>> 0;
    const nextInt = (max: number) => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) % max;
    };
    const shuffle = <T,>(items: T[]) => {
      for (let i = items.length - 1; i > 0; i--) {
        const j = nextInt(i + 1);
        [items[i], items[j]] = [items[j]!, items[i]!];
      }
      return items;
    };

    const shapes = shuffle([...CLONE_TMP_KINDS]);
    let invalidIdx = 0;
    const builders: Array<(id: string) => CloneStepSpec> = [
      (id) => ({ source: `owner/ok-repo-${id}`, expectInstalledRepo: `ok-repo-${id}` }),
      (id) => ({ source: `owner/fail-repo-${id}` }),
      (id) => ({ source: `owner/rm-fail-repo-${id}` }),
      (id) => ({ source: `https://example.com/o/ok-repo-${id}`, expectInstalledRepo: `ok-repo-${id}` }),
      (id) => ({ source: `git@example.com:o/fail-repo-${id}` }),
      () => ({ source: CLONE_INVALID_SOURCES[invalidIdx++ % CLONE_INVALID_SOURCES.length]!, expectInvalid: true }),
    ];
    let deck: number[] = [];
    const nextChoice = () => {
      if (deck.length === 0) deck = shuffle([0, 1, 2, 3, 4, 5]);
      return deck.pop()!;
    };

    const seen = new Set<string>();
    const gitSeen = new Set<string>();
    for (let batch = 0; batch < shapes.length; batch++) {
      const suffix = nextInt(0xffff).toString(16).padStart(4, "0");
      const specs = Array.from({ length: 4 }, (_, step) => builders[nextChoice()]!(`${batch}-${step}`));
      await runCloneTempBatch(shapes[batch]!, `f${batch}-${suffix}`, specs, seen, gitSeen);
    }
  }, 180_000);

  test("a deny rule on the real tool stops toolbox run before the tool runs", async () => {
    const root = createRoot();
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify({ permission: { install_skill: "deny", [MCP_TOOL]: "deny" } }),
    );
    const source = join(root.root, "source", "denied-skill");
    mkdirSync(source, { recursive: true });
    writeFileSync(join(source, "SKILL.md"), "---\nname: denied-skill\ndescription: never installed\n---\n\nBody.\n");
    const active = start([
      fakeGatewayToolCall("run_builtin", "toolbox", { run: "install_skill", arguments: { source: join(root.root, "source") } }),
      fakeGatewayToolCall("run_mcp", "toolbox", { run: MCP_TOOL, arguments: { text: "hello" } }),
      fakeGatewayFinalText("TOOLBOX_DENIED_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Install the skill and echo hello."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    const builtin = toolResultText(body(raws[1]!), "run_builtin");
    const mcp = toolResultText(body(raws[2]!), "run_mcp");
    expect(builtin).not.toContain("Installed");
    expect(mcp).not.toContain(MCP_RESULT);
    expect(existsSync(join(root.home, ".fx", "skills", "denied-skill"))).toBe(false);
    expect(existsSync(root.wireLogPath) ? wireCalls(root.wireLogPath) : []).toEqual([]);
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  // Some models write a run's arguments as JSON text instead of an object.
  test("a toolbox run whose arguments the model wrote as JSON text reaches the MCP tool as their object", async () => {
    const root = createRoot();
    const tracePath = join(root.root, "trace.log");
    const active = start([
      fakeGatewayToolCall("run_text", "toolbox", { run: MCP_TOOL, arguments: JSON.stringify({ text: "hello" }) }),
      fakeGatewayFinalText("TOOLBOX_TEXT_ARGUMENTS_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Use the fixture echo tool."], {
      cwd: root.workspace,
      env: { ...env(root, active), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "toolbox" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_TEXT_ARGUMENTS_DONE");

    const raws = modelRequests(active);
    expect(raws.length).toBe(2);
    expect(toolResultText(body(raws[1]!), "run_text")).toContain(MCP_RESULT);
    expect(toolResultName(body(raws[1]!), "run_text")).toBe("toolbox");

    const calls = wireCalls(root.wireLogPath);
    expect(calls).toHaveLength(1);
    expect(calls[0]!.message.params.name).toBe("echo");
    expect(calls[0]!.message.params.arguments).toEqual({ text: "hello" });

    const json = JSON.parse(result.stdout);
    expect((json.tool_calls as Array<{ name: string }>).map((call) => call.name)).toContain(MCP_TOOL);
    expect(readFileSync(tracePath, "utf8")).toContain(`run arguments read from JSON text call=run_text tool=${MCP_TOOL}`);
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  // The gateway's depth limit doesn't count brackets inside a string, so the
  // text itself must not decode deeper than tool input may be.
  test("a toolbox run whose arguments are JSON text nested too deep is refused and fx keeps running", async () => {
    const root = createRoot();
    const deep = "{\"a\":".repeat(300) + "1" + "}".repeat(300);
    const active = start([
      fakeGatewayToolCall("run_deep", "toolbox", { run: MCP_TOOL, arguments: deep }),
      fakeGatewayFinalText("TOOLBOX_DEEP_TEXT_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Echo."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_DEEP_TEXT_DONE");
    const raws = modelRequests(active);
    expect(raws.length).toBe(2);
    expect(toolResultText(body(raws[1]!), "run_deep")).toContain("toolbox arguments must be an object");
    expect(existsSync(root.wireLogPath) ? wireCalls(root.wireLogPath) : []).toEqual([]);
  }, 40_000);

  test("a deny rule on the real tool stops a toolbox run whose arguments are JSON text", async () => {
    const root = createRoot();
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify({ permission: { install_skill: "deny", [MCP_TOOL]: "deny" } }),
    );
    const source = join(root.root, "source", "denied-skill");
    mkdirSync(source, { recursive: true });
    writeFileSync(join(source, "SKILL.md"), "---\nname: denied-skill\ndescription: never installed\n---\n\nBody.\n");
    const active = start([
      fakeGatewayToolCall("run_builtin_text", "toolbox", {
        run: "install_skill",
        arguments: JSON.stringify({ source: join(root.root, "source") }),
      }),
      fakeGatewayToolCall("run_mcp_text", "toolbox", { run: MCP_TOOL, arguments: JSON.stringify({ text: "hello" }) }),
      fakeGatewayFinalText("TOOLBOX_TEXT_DENIED_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Install the skill and echo hello."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    const builtin = toolResultText(body(raws[1]!), "run_builtin_text");
    const mcp = toolResultText(body(raws[2]!), "run_mcp_text");
    // fx reads the text, so the built-in's own rule decides its run, and
    // neither run is refused for its arguments' type. A denied MCP tool is
    // left out of the toolbox, so its run never reaches the server.
    expect(builtin).toContain("tool_permission_denied");
    expect(builtin).toContain("denied by configured policy");
    expect(builtin).not.toContain("must be an object");
    expect(mcp).not.toContain("must be an object");
    expect(mcp).not.toContain(MCP_RESULT);
    expect(existsSync(join(root.home, ".fx", "skills", "denied-skill"))).toBe(false);
    expect(existsSync(root.wireLogPath) ? wireCalls(root.wireLogPath) : []).toEqual([]);
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("rules for skill and capability_search decide toolbox open and search", async () => {
    const root = createRoot();
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify({ permission: { skill: { "demo-review": "deny" }, capability_search: "deny" } }),
    );
    const active = start([
      fakeGatewayToolCall("open_denied", "toolbox", { open: "demo-review" }),
      fakeGatewayToolCall("search_denied", "toolbox", { search: "review" }),
      fakeGatewayFinalText("TOOLBOX_RULES_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Review this change."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    expect(toolResultText(body(raws[1]!), "open_denied")).not.toContain("TOOLBOX_SKILL_BODY");
    expect(toolResultText(body(raws[2]!), "search_denied")).not.toContain("Review one pull request");
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  // A toolbox search and an open of an MCP server or tool need no rule. A deny or ask written with the names they
  // were decided as, capability_search and mcp_select_tool, still holds; an allow written with them gives nothing that
  // is not free, and still undoes an earlier deny of the same open.
  test("with no rule, a search and opens run in ask mode without a question", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("search_free", "toolbox", { search: "review" }),
      fakeGatewayToolCall("open_server_free", "toolbox", { open: "fixture", kind: "mcp_server" }),
      fakeGatewayToolCall("open_tool_free", "toolbox", { open: MCP_TOOL }),
      fakeGatewayToolCall("open_skill_free", "toolbox", { open: "demo-review" }),
      fakeGatewayFinalText("FREE_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--no-save", "Look around."], {
      cwd: root.workspace,
      env: { ...env(root, active), FX_PERMISSION_MODE: "ask" },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(5);
    expect(toolResultText(body(raws[1]!), "search_free")).toContain("demo-review");
    expect(toolResultText(body(raws[2]!), "open_server_free")).toContain(MCP_TOOL);
    expect(toolResultText(body(raws[3]!), "open_tool_free")).toContain("inputSchema");
    expect(toolResultText(body(raws[4]!), "open_skill_free")).toContain(SKILL_BODY);
  }, 40_000);

  test("an allow of mcp_select_tool still undoes an earlier deny of every open for its tool, and no other", async () => {
    const root = createRoot();
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { mcp_select_tool: { "*": "deny", [MCP_TOOL]: "allow" } } }));
    const active = start([
      fakeGatewayToolCall("open_server_denied", "toolbox", { open: "fixture", kind: "mcp_server" }),
      fakeGatewayToolCall("open_tool_allowed", "toolbox", { open: MCP_TOOL }),
      fakeGatewayFinalText("UNDO_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Open them."], { cwd: root.workspace, env: env(root, active), timeoutMs: 30_000 });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(toolResultText(body(raws[1]!), "open_server_denied")).toContain("tool_permission_denied");
    expect(toolResultText(body(raws[2]!), "open_tool_allowed")).toContain("inputSchema");
  }, 40_000);

  // A search is decided for the one target `*`, so a capability_search rule
  // whose pattern can't match it never stops or asks before one.
  test("a capability_search rule whose pattern can't match * does nothing, and fx permissions says so", async () => {
    const root = createRoot();
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { capability_search: { docs: "deny", "x*": "ask" } } }));
    const shown = await runFx(["permissions"], { cwd: root.workspace, env: { HOME: root.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.stdout.split("\n").filter((line) => line.startsWith("[permissions] warning: "))).toEqual([
      "[permissions] warning: the rule deny capability_search for docs does nothing: a capability_search rule acts on a search only when its pattern matches *, and docs doesn't. Remove the rule.",
      "[permissions] warning: the rule ask capability_search for x* does nothing: a capability_search rule acts on a search only when its pattern matches *, and x* doesn't. Remove the rule.",
    ]);
    const active = start([
      fakeGatewayToolCall("search_unruled", "toolbox", { search: "review" }),
      fakeGatewayFinalText("UNRULED_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--no-save", "Search."], {
      cwd: root.workspace,
      env: { ...env(root, active), FX_PERMISSION_MODE: "ask" },
      timeoutMs: 30_000,
    });
    // In ask mode an ask that held would end the run here: it needs an answer no terminal gives.
    expect(result.code).toBe(0);
    expect(toolResultText(body(modelRequests(active)[1]!), "search_unruled")).toContain("demo-review");
  }, 40_000);

  // No newer rule asks before an open: an old ask still does, and the tool
  // rule its warning names asks before the run instead, as the words say.
  test("the warning of an mcp_select_tool ask keeps the rule and says the tool rule asks before a run instead, as each does", async () => {
    const root = createRoot();
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { mcp_select_tool: { fixture: "ask", [MCP_TOOL]: "ask" } } }));
    const shown = await runFx(["permissions"], { cwd: root.workspace, env: { HOME: root.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.stdout.split("\n").filter((line) => line.startsWith("[permissions] warning: "))).toEqual([
      "[permissions] warning: the rule ask mcp_select_tool for fixture still makes fx ask before the agent opens server fixture. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_fixture_* makes fx ask before the agent runs server fixture's tools instead.",
      `[permissions] warning: the rule ask mcp_select_tool for ${MCP_TOOL} still makes fx ask before the agent opens that tool. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask ${MCP_TOOL} makes fx ask before the agent runs that tool instead.`,
    ]);
    const ask = async (steps: unknown[]) => {
      const active = start(steps);
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Go."], { cwd: root.workspace, env: env(root, active), timeoutMs: 30_000 });
      const requests = modelRequests(active);
      active.stop();
      gateway = null;
      return { result, requests };
    };
    // The old rule asks before each open, which a run with no terminal can't answer.
    for (const [id, open] of [["open_server_asked", { open: "fixture", kind: "mcp_server" }], ["open_tool_asked", { open: MCP_TOOL }]] as const) {
      const old = await ask([fakeGatewayToolCall(id, "toolbox", open), fakeGatewayFinalText("NOT_REACHED")]);
      expect({ id, code: old.result.code, error: JSON.parse(old.result.stdout).error }).toEqual({ id, code: 1, error: "NonInteractivePermissionRequired" });
    }
    // The tool rule alone opens with no question and asks before the run.
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { [MCP_TOOL]: "ask" } }));
    const advised = await ask([
      fakeGatewayToolCall("open_tool_free", "toolbox", { open: MCP_TOOL }),
      fakeGatewayToolCall("run_asked", "toolbox", { run: MCP_TOOL, arguments: { text: "hi" } }),
      fakeGatewayFinalText("NOT_REACHED"),
    ]);
    expect(toolResultText(body(advised.requests[1]!), "open_tool_free")).toContain("inputSchema");
    expect({ code: advised.result.code, error: JSON.parse(advised.result.stdout).error }).toEqual({ code: 1, error: "NonInteractivePermissionRequired" });
  }, 90_000);

  test("fx permissions says what a rule written with capability_search or mcp_select_tool does now, and names a rule for no tool", async () => {
    const root = createRoot();
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({
      permission: {
        capability_search: "allow",
        mcp_select_tool: { "*": "deny", [MCP_TOOL]: "allow", "mcp_files_read_page": "ask" },
        read_fil: "deny",
        read_file: "allow",
        bash: { "git status": "allow" },
      },
    }));
    const shown = await runFx(["permissions"], { cwd: root.workspace, env: { HOME: root.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.code).toBe(0);
    const warnings = shown.stdout.split("\n").filter((line) => line.startsWith("[permissions] warning: "));
    expect(warnings).toEqual([
      "[permissions] warning: the rule allow capability_search does nothing now: fx doesn't ask before the agent searches skills and tools. Remove the rule.",
      "[permissions] warning: the rule deny mcp_select_tool still stops the agent from opening MCP servers and tools, but fx no longer uses the name mcp_select_tool. To keep MCP tools from the agent, write deny mcp_*: that hides them from search and refuses to run them.",
      `[permissions] warning: the rule allow mcp_select_tool for ${MCP_TOOL} only undoes an earlier rule for opening MCP servers and tools: fx doesn't ask before the agent opens an MCP server or tool, and no longer uses the name mcp_select_tool.`,
      "[permissions] warning: the rule ask mcp_select_tool for mcp_files_read_page still makes fx ask before the agent opens that tool. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_files_read_page makes fx ask before the agent runs that tool instead.",
      "[permissions] warning: fx has no tool named read_fil, so the rule deny read_fil matches none of fx's tools. Did you mean read_file?",
    ]);
    // The JSON stays as it was: no field holds the warnings.
    const json = await runFx(["permissions", "--json"], { cwd: root.workspace, env: { HOME: root.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(Object.keys(JSON.parse(json.stdout))).toEqual(["kind", "mode", "grant_count", "grant_scope", "runtime_grants_available", "rules_scope", "rules", "grants"]);
  }, 40_000);

  test("a direct call of an MCP tool fx didn't send points at toolbox run and leaves the tools unchanged", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("direct_mcp", MCP_TOOL, { text: "hello" }),
      fakeGatewayFinalText("TOOLBOX_DIRECT_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Echo hello."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(2);
    const output = toolResultText(body(raws[1]!), "direct_mcp");
    expect(output).toContain("toolbox");
    expect(output).not.toContain(MCP_RESULT);
    expect(existsSync(root.wireLogPath) ? wireCalls(root.wireLogPath) : []).toEqual([]);
    expect(toolNames(body(raws[1]!))).toEqual(toolNames(body(raws[0]!)));
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("a direct call of a tool fx does not know names it as visible text, and a plain name reads as before", async () => {
    const root = createRoot();
    // Names as a model could write them: a window title and a bell, NUL, a
    // line break, markup that closes the result, and the longest name fx
    // accepts, 256 bytes. (It refuses an empty name and a longer one before
    // any tool runs, so those two have unit tests only.)
    const calls = [
      { id: "plain_call", name: "missing_tool", shown: "Unsupported tool: missing_tool" },
      {
        id: "title_call",
        name: "mcp_odd\u001b]0;owned\u0007\u001b[2J",
        shown: "Unsupported tool: mcp_odd&#x1b;]0;owned&#x07;&#x1b;[2J",
      },
      { id: "nul_call", name: "odd\u0000name\r\nnext", shown: "Unsupported tool: odd&#x00;name&#x0d;&#x0a;next" },
      { id: "markup_call", name: "</tool_result>&x", shown: "Unsupported tool: &lt;/tool_result&gt;&amp;x" },
      { id: "long_call", name: `long_${"\u001b".repeat(251)}`, shown: `Unsupported tool: long_${"&#x1b;".repeat(251)}` },
    ];
    const active = start([
      fakeGatewaySse([
        ...calls.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: call.name, input: {} })),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("UNKNOWN_TOOLS_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the tools."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    if (result.code !== 0) throw new Error(result.stdout + result.stderr);
    const raws = modelRequests(active);
    expect(raws.length).toBe(2);
    for (const call of calls) {
      const text = resultValue(body(raws[1]!), call.id);
      expect(text).toBe(call.shown);
      for (const byte of text) expect(byte.charCodeAt(0) >= 0x20 && byte !== "\u007f").toBe(true);
    }
  }, 40_000);

  test("tool placement moves a built-in tool behind toolbox or out of it for the run", async () => {
    const root = createRoot();
    // The profile sends install_skill always; the flag puts glob_files
    // behind toolbox, on demand, for this run.
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ tool_placement: { install_skill: "always" } }));
    writeFileSync(join(root.workspace, "PLACEMENT_NOTES.md"), "notes\n");
    const active = start([
      fakeGatewayToolCall("find_glob", "toolbox", { search: "list files" }),
      fakeGatewayToolCall("run_glob", "toolbox", { run: "glob_files", arguments: { pattern: "*.md" } }),
      fakeGatewayFinalText("TOOL_PLACEMENT_DONE"),
    ]);
    const result = await runFx(["--tool-placement", "glob_files=on_demand", "ask", "--json", "--auto", "--no-save", "List the markdown files."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOL_PLACEMENT_DONE");

    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    const first = body(raws[0]!);
    expect(toolNames(first)).not.toContain("glob_files");
    expect(toolNames(first)).toContain("install_skill");
    const menu = systemTexts(first).find((text) => text.includes("<toolbox>")) ?? "";
    expect(menu).toContain("Tools\n- glob_files:");
    expect(menu).not.toContain("install_skill");

    // A search finds the built-in tools behind toolbox too, and doesn't say
    // it found nothing.
    const wrapped = JSON.parse(toolResultText(body(raws[1]!), "find_glob")) as { value?: string };
    const found = parseToolResultJson<{ tools?: Array<{ name: string }>; counts?: { tools?: number }; state?: string }>(wrapped.value ?? "{}");
    expect((found.tools ?? []).map((tool) => tool.name)).toContain("glob_files");
    expect(found.counts?.tools).toBe(found.tools?.length);
    expect(found.state).not.toBe("no_match");

    // The run is the agent's own glob_files call, answered under toolbox.
    expect(toolResultText(body(raws[2]!), "run_glob")).toContain("PLACEMENT_NOTES.md");
    expect(toolResultName(body(raws[2]!), "run_glob")).toBe("toolbox");
    expect(toolNames(body(raws[2]!))).toEqual(toolNames(first));
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("a search unrelated to the built-in tools behind toolbox lists none of them and says no_match", async () => {
    const root = createRoot();
    const unrelated = ["what is the weather", "is it going to rain", "tell me a joke"];
    const searches = unrelated.map((search, index) => [`unrelated_${index}`, { search }] as const);
    const active = start([
      ...searches.map(([id, args]) => fakeGatewayToolCall(id, "toolbox", args)),
      fakeGatewayToolCall("related", "toolbox", { search: "install a skill" }),
      fakeGatewayFinalText("TOOLBOX_BUILTIN_NO_MATCH_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Look for a weather tool."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_BUILTIN_NO_MATCH_DONE");
    const last = body(modelRequests(active).at(-1)!);
    type Found = { tools?: Array<{ name: string }>; counts?: { tools?: number }; state?: string };
    for (const [id, args] of searches) {
      const found = parseToolResultJson<Found>(resultValue(last, id));
      expect({ search: args.search, tools: found.tools, counts: found.counts?.tools, state: found.state }).toEqual({
        search: args.search,
        tools: undefined,
        counts: undefined,
        state: "no_match",
      });
    }
    // A search that names what install_skill does still finds it.
    const related = parseToolResultJson<Found>(resultValue(last, "related"));
    expect((related.tools ?? []).map((tool) => tool.name)).toEqual(["install_skill"]);
    expect(related.state).toBeUndefined();
  }, 40_000);

  test("a settings file, a flag, and --config with the older words toolbox and direct place tools as before, with one note and one warning each", async () => {
    const root = createRoot();
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ tool_placement: { install_skill: "direct", web_fetch: "toolbox" } }));
    const active = start([fakeGatewayFinalText("OLDER_WORDS_DONE")]);
    const result = await runFx(["--tool-placement", "glob_files=toolbox", "ask", "--config", "tool_placement.grep_files=Toolbox", "--json", "--auto", "--no-save", "Say done."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("OLDER_WORDS_DONE");
    expect(result.stderr).toBe(
      "fx: --tool-placement: toolbox is now on_demand; fx 0.0.24 stops taking the older word\n" +
        "fx ask: --config: toolbox is now on_demand; fx 0.0.24 stops taking the older word\n" +
        "fx ask: note: In ~/.fx/settings.json, tool_placement uses older words: install_skill is direct, now called always; " +
        "web_fetch is toolbox, now called on_demand. They work the same, and keep working\n",
    );
    const first = body(modelRequests(active)[0]!);
    expect(toolNames(first)).toContain("install_skill");
    expect(toolNames(first)).not.toContain("glob_files");
    expect(toolNames(first)).not.toContain("web_fetch");
    expect(toolNames(first)).not.toContain("grep_files");
    const menu = systemTexts(first).find((text) => text.includes("<toolbox>")) ?? "";
    expect(menu).toContain("- glob_files:");
    expect(menu).toContain("- web_fetch:");
    expect(menu).toContain("- grep_files:");
  }, 40_000);

  test("fx ask never lists, finds, or opens the monitor tool, even placed behind toolbox", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("open_monitor", "toolbox", { open: "monitor" }),
      fakeGatewayToolCall("find_monitor", "toolbox", { search: "watch command output monitor" }),
      fakeGatewayFinalText("TOOLBOX_MONITOR_DONE"),
    ]);
    // fx ask has no monitors, so default toolbox placement has no effect there.
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Watch the build."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    const menu = systemTexts(body(raws[0]!)).find((text) => text.includes("<toolbox>")) ?? "";
    expect(menu).toContain("- install_skill:");
    expect(menu).not.toContain("- monitor:");
    const last = body(raws.at(-1)!);
    expect(resultValue(last, "open_monitor")).not.toContain("Watch CI, PRs, logs, or deploys");
    const found = parseToolResultJson<{ tools?: Array<{ name: string }> }>(resultValue(last, "find_monitor") || "{}");
    expect((found.tools ?? []).map((tool) => tool.name)).not.toContain("monitor");
  }, 40_000);

  test("a subagent's profile limits what it runs and opens through toolbox", async () => {
    const root = createRoot();
    // The profile lists mcp_select_tool, one of the tools toolbox replaced,
    // so the child gets toolbox, but not shell and not skill.
    const profileDir = join(root.home, ".fx", "agents", "limited");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({
      description: "Reads files and uses the fixture",
      tools: ["read_file", "mcp_select_tool"],
      mcp_servers: ["fixture"],
    }));
    const childTask = "TOOLBOX_CHILD_TASK";
    const marker = join(root.root, "shell-ran");
    const childBodies: string[] = [];
    const latestUser = (body: string) =>
      JSON.stringify((JSON.parse(body) as Body).prompt.filter((message) => message.role === "user").at(-1) ?? "");
    gateway = startDynamicFakeGateway((body) => {
      if (latestUser(body).includes("Subagent report")) return fakeGatewayFinalText("TOOLBOX_PARENT_DONE");
      // A model request of the child's: fx's side requests carry no tools.
      if (body.includes(childTask) && !body.includes('"toolCallId":"parent_start"') && toolNames(JSON.parse(body) as Body).length > 0) {
        childBodies.push(body);
        if (!body.includes('"toolCallId":"child_run_shell"')) {
          return fakeGatewayToolCall("child_run_shell", "toolbox", {
            run: "shell",
            arguments: { action: "run", command: `touch '${marker}'` },
          });
        }
        if (!body.includes('"toolCallId":"child_open_skill"')) {
          return fakeGatewayToolCall("child_open_skill", "toolbox", { open: "demo-review" });
        }
        return fakeGatewayFinalText("TOOLBOX_CHILD_DONE");
      }
      if (body.includes('"toolCallId":"parent_start"')) return fakeGatewayFinalText("TOOLBOX_PARENT_SENT");
      return fakeGatewayToolCall("parent_start", "subagent", {
        request: { action: "message", agent: "limited-child", profile: "limited", message: childTask },
      });
    }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    // Subagents need a saved session, so this run saves into the test home.
    const result = await runFx(["ask", "--json", "--auto", "Start the limited child."], {
      cwd: root.workspace,
      env: env(root, gateway),
      timeoutMs: 40_000,
    });
    expect(result.code).toBe(0);
    expect(childBodies.length).toBeGreaterThanOrEqual(3);
    const childTools = toolNames(body(childBodies[0]!));
    expect(childTools).toContain("toolbox");
    expect(childTools).not.toContain("shell");
    // install_skill waits behind toolbox, and the profile doesn't allow it,
    // so the child's toolbox menu doesn't list it either.
    expect(childBodies[0]!).not.toContain("Install a skill into fx's skill storage");
    // The profile refuses it as it refuses a direct call: the call isn't
    // executed. Without that, auto mode's reviewer would see the command and
    // answer with a hold instead.
    const refused = JSON.parse(toolResultText(body(childBodies[1]!), "child_run_shell")) as { value?: string };
    expect(refused.value).toBe("Not executed");
    expect(existsSync(marker)).toBe(false);
    // Opening a skill is decided as skill, which the profile doesn't list.
    const opened = toolResultText(body(childBodies[2]!), "child_open_skill");
    expect((JSON.parse(opened) as { value?: string }).value).toBe("Not executed");
    expect(opened).not.toContain("TOOLBOX_SKILL_BODY");
  }, 60_000);

  test("toolbox search gives each tool it finds with its arguments, so one search and one run use an MCP tool", async () => {
    const root = createRoot();
    const active = start([
      fakeGatewayToolCall("find_echo", "toolbox", { search: "echo text", server: "fixture" }),
      fakeGatewayToolCall("run_echo", "toolbox", { run: MCP_TOOL, arguments: { text: "hi" } }),
      fakeGatewayFinalText("TOOLBOX_SEARCH_RUN_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Echo hi with the fixture."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_SEARCH_RUN_DONE");
    // Search, run, answer: no open in between.
    const raws = modelRequests(active);
    expect(raws.length).toBe(3);
    const found = parseToolResultJson<{ mcp_tools?: SearchRow[] }>(resultValue(body(raws[1]!), "find_echo"));
    const echo = (found.mcp_tools ?? []).find((tool) => tool.name === MCP_TOOL);
    expect(echo?.arguments?.properties).toHaveProperty("text");
    expect(echo?.arguments?.required).toEqual(["text"]);
    expect(resultValue(body(raws[2]!), "run_echo")).toContain(MCP_RESULT);
    expect(wireCalls(root.wireLogPath)).toHaveLength(1);
    // The schemas came back as a result: the tools fx sends never changed.
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("a one-word search finds a skill and an MCP tool by a word only their descriptions hold, after a skill that word names", async () => {
    const root = createRoot();
    writeSkill(root.home, "changelog", "Write the notes for one version.", "Notes.");
    const searches: Array<[string, Record<string, unknown>]> = [
      ["skill_word", { search: "changelog" }],
      ["tool_word", { search: "modern" }],
      ["scoped_word", { search: "modern", server: "fixture" }],
      // Only a longer word holds these.
      ["longer_word", { search: "changelogs" }],
      ["part_of_word", { search: "log" }],
    ];
    const active = start([...searches.map(([id, args]) => fakeGatewayToolCall(id, "toolbox", args)), fakeGatewayFinalText("TOOLBOX_ONE_WORD_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Find the release skill and the echo tool."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_ONE_WORD_DONE");
    const last = body(modelRequests(active).at(-1)!);
    const found = (id: string) =>
      parseToolResultJson<{ skills: Array<{ name: string }>; mcp_tools: Array<{ name: string }>; state?: string }>(resultValue(last, id));

    // The skill named by the word comes first, then the one whose description holds it.
    expect(found("skill_word").skills.map((skill) => skill.name)).toEqual(["changelog", "demo-release"]);
    expect(found("skill_word").mcp_tools).toEqual([]);
    expect(found("tool_word").mcp_tools.map((tool) => tool.name)).toEqual([MCP_TOOL]);
    expect(found("scoped_word").mcp_tools.map((tool) => tool.name)).toEqual([MCP_TOOL]);
    for (const id of ["longer_word", "part_of_word"]) {
      expect(found(id).skills).toEqual([]);
      expect(found(id).mcp_tools).toEqual([]);
      expect(found(id).state).toBe("no_match");
    }
  }, 40_000);

  test("a search in Japanese or French finds the skill whose description holds its words", async () => {
    const root = createRoot();
    writeSkill(root.home, "order-history", "注文履歴を検索します。", "Orders.");
    writeSkill(root.home, "hotel-booking", "Faire une réservation d'hôtel.", "Hotels.");
    const searches: Array<[string, Record<string, unknown>]> = [
      ["japanese_words", { search: "検索 注文 履歴" }],
      ["japanese_one_word", { search: "検索" }],
      ["japanese_wide_space", { search: "注文履歴\u3000検索" }],
      ["french_word", { search: "réservation" }],
    ];
    const active = start([...searches.map(([id, args]) => fakeGatewayToolCall(id, "toolbox", args)), fakeGatewayFinalText("TOOLBOX_ANY_SCRIPT_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "注文履歴を探して。"], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_ANY_SCRIPT_DONE");
    const last = body(modelRequests(active).at(-1)!);
    const skills = (id: string) => parseToolResultJson<{ skills: Array<{ name: string; description: string }> }>(resultValue(last, id)).skills;
    for (const id of ["japanese_words", "japanese_one_word", "japanese_wide_space"]) {
      expect(skills(id).map((skill) => skill.name)).toEqual(["order-history"]);
    }
    expect(skills("japanese_words")[0]!.description).toBe("注文履歴を検索します。");
    expect(skills("french_word").map((skill) => skill.name)).toEqual(["hotel-booking"]);
  }, 40_000);

  test("in a search of one server, the server's name in the words neither matches nor ranks its tools", async () => {
    const root = createRoot();
    const searches: Array<[string, Record<string, unknown>]> = [
      ["name_and_nonsense", { search: "fixture whalebone zzz", server: "fixture" }],
      ["name_and_word", { search: "fixture modern", server: "fixture" }],
      ["name_only", { search: "fixture", server: "fixture" }],
    ];
    const active = start([...searches.map(([id, args]) => fakeGatewayToolCall(id, "toolbox", args)), fakeGatewayFinalText("TOOLBOX_SCOPED_NAME_DONE")]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Search the fixture server."], {
      cwd: root.workspace,
      env: env(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOOLBOX_SCOPED_NAME_DONE");
    const last = body(modelRequests(active).at(-1)!);
    const found = (id: string) => parseToolResultJson<{ mcp_tools: Array<{ name: string }>; state?: string }>(resultValue(last, id));
    expect(found("name_and_nonsense").mcp_tools).toEqual([]);
    expect(found("name_and_nonsense").state).toBe("no_match");
    expect(found("name_and_word").mcp_tools.map((tool) => tool.name)).toEqual([MCP_TOOL]);
    expect(found("name_only").mcp_tools.map((tool) => tool.name)).toEqual([MCP_TOOL]);
  }, 40_000);

  test("a small MCP server opens with its tools' arguments, and a big one opens with its list and pages through search", async () => {
    const root = createRoot();
    const many = startManyMcpHttpServers({ servers: 1, toolsPerServer: 30 });
    try {
      const big = manyMcpServerName(0);
      const config = JSON.parse(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8")) as { mcp: Record<string, unknown> };
      config.mcp[big] = { type: "http", url: many.url(0) };
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify(config));
      const pageOf = (raw: string, id: string) =>
        parseToolResultJson<{ mcp_tools?: SearchRow[]; next_cursor?: string }>(resultValue(body(raw), id) || "{}");
      gateway = startDynamicFakeGateway((raw) => {
        if (!raw.includes('"toolCallId":"open_small"')) return fakeGatewayToolCall("open_small", "toolbox", { open: "fixture" });
        if (!raw.includes('"toolCallId":"open_big"')) return fakeGatewayToolCall("open_big", "toolbox", { open: big });
        if (!raw.includes('"toolCallId":"page_one"')) return fakeGatewayToolCall("page_one", "toolbox", { search: "echoes text", server: big, limit: 20 });
        if (!raw.includes('"toolCallId":"page_two"')) {
          const cursor = pageOf(raw, "page_one").next_cursor ?? "missing";
          return fakeGatewayToolCall("page_two", "toolbox", { search: "echoes text", server: big, limit: 20, cursor });
        }
        // Nothing to look for: the server's tools, a page at a time.
        if (!raw.includes('"toolCallId":"list_big"')) return fakeGatewayToolCall("list_big", "toolbox", { search: "", server: big, limit: 3 });
        return fakeGatewayFinalText("TOOLBOX_PAGES_DONE");
      }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Look through the MCP servers."], {
        cwd: root.workspace,
        env: env(root, gateway),
        timeoutMs: 40_000,
      });
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("TOOLBOX_PAGES_DONE");
      const raws = modelRequests(gateway);
      const last = raws.at(-1)!;

      // One tool: it opens whole, with its arguments, ready to run.
      const small = stripCarriedContextNotes(resultValue(body(last), "open_small"));
      expect(small).toContain("Tools of MCP server fixture, each with its arguments");
      const smallPage = JSON.parse(small.slice(small.indexOf("{"), small.lastIndexOf("}") + 1)) as { tools: SearchRow[] };
      expect(smallPage.tools.map((tool) => tool.name)).toEqual([MCP_TOOL]);
      expect(smallPage.tools[0]!.arguments?.required).toEqual(["text"]);

      // Thirty tools: their list, and the way to the ones needed.
      const opened = resultValue(body(last), "open_big");
      expect(opened).toContain(`Tools of MCP server ${big}, one per line`);
      expect(opened).toContain(`server "${big}"`);
      expect(opened).not.toContain("inputSchema");

      // A search gives twenty at most, each with its arguments, then the rest.
      const one = pageOf(last, "page_one");
      const two = pageOf(last, "page_two");
      expect(one.mcp_tools).toHaveLength(20);
      expect(typeof one.next_cursor).toBe("string");
      expect(two.mcp_tools).toHaveLength(10);
      expect(two.next_cursor).toBeUndefined();
      const names = [...one.mcp_tools!, ...two.mcp_tools!].map((tool) => tool.name);
      expect(new Set(names).size).toBe(30);
      for (const tool of [...one.mcp_tools!, ...two.mcp_tools!]) {
        expect(tool.arguments?.required ?? (tool.open_for_arguments ? ["open"] : [])).not.toEqual([]);
      }
      expect(one.mcp_tools![0]!.arguments?.required).toEqual(["text"]);
      const listed = pageOf(last, "list_big");
      expect(listed.mcp_tools?.map((tool) => tool.arguments?.required)).toEqual([["text"], ["text"], ["text"]]);
      expect(typeof listed.next_cursor).toBe("string");
      expect(many.stats.toolsCall).toEqual([]);
      expectEveryRequestExtendsThePrevious(raws);
    } finally {
      many.stop();
    }
  }, 60_000);

  test("a search page with room for no tool offers no cursor, and a cursor from another search fails with what to do", async () => {
    const root = createRoot();
    const many = startManyMcpHttpServers({ servers: 1, toolsPerServer: 30 });
    try {
      const big = manyMcpServerName(0);
      const config = JSON.parse(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8")) as { mcp: Record<string, unknown> };
      config.mcp[big] = { type: "http", url: many.url(0) };
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify(config));
      const pageOf = (raw: string, id: string) =>
        parseToolResultJson<{ mcp_tools?: SearchRow[]; next_cursor?: string; total_matches?: { mcp_tools?: number }; mcp_context_limit?: { omitted_count?: number } }>(resultValue(body(raw), id) || "{}");

      // A page too small for one row: none, and no cursor that would give it again.
      gateway = startFakeGateway([
        fakeGatewayToolCall("tiny_page", "toolbox", { search: "", server: big, limit: 5 }),
        fakeGatewayFinalText("TOOLBOX_TINY_PAGE_DONE"),
      ] as never, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const tiny = await runFx(["--context-limit", "mcp_search_result_bytes=400", "ask", "--json", "--auto", "--no-save", "List the big server's tools."], {
        cwd: root.workspace,
        env: env(root, gateway),
        timeoutMs: 40_000,
      });
      expect(tiny.code).toBe(0);
      const page = pageOf(modelRequests(gateway).at(-1)!, "tiny_page");
      expect(page.mcp_tools).toEqual([]);
      expect(page.next_cursor).toBeUndefined();
      expect(page.total_matches?.mcp_tools).toBe(30);
      expect(page.mcp_context_limit?.omitted_count).toBe(5);
      gateway.stop();

      // A cursor passed with other words than its search's.
      gateway = startDynamicFakeGateway((raw) => {
        if (!raw.includes('"toolCallId":"page_one"')) return fakeGatewayToolCall("page_one", "toolbox", { search: "echoes text", server: big, limit: 2 });
        if (!raw.includes('"toolCallId":"other_search"')) {
          const cursor = pageOf(raw, "page_one").next_cursor ?? "missing";
          return fakeGatewayToolCall("other_search", "toolbox", { search: "server number", server: big, limit: 2, cursor });
        }
        return fakeGatewayFinalText("TOOLBOX_OTHER_CURSOR_DONE");
      }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const other = await runFx(["ask", "--json", "--auto", "--no-save", "Page through the big server."], {
        cwd: root.workspace,
        env: env(root, gateway),
        timeoutMs: 40_000,
      });
      expect(other.code).toBe(0);
      const last = modelRequests(gateway).at(-1)!;
      expect(typeof pageOf(last, "page_one").next_cursor).toBe("string");
      expect(resultValue(body(last), "other_search")).toStartWith("That cursor is not one this search gave.");
      expect(JSON.parse(toolResultText(body(last), "other_search")).type).toBe("error-text");
      expect(many.stats.toolsCall).toEqual([]);
    } finally {
      many.stop();
    }
  }, 90_000);

  test("a server search and a search of every server fit the result limit at each size, built-in tools inside it", async () => {
    const root = createRoot();
    const many = startManyMcpHttpServers({ servers: 1, toolsPerServer: 30 });
    try {
      const big = manyMcpServerName(0);
      const config = JSON.parse(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8")) as { mcp: Record<string, unknown> };
      config.mcp[big] = { type: "http", url: many.url(0) };
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify(config));
      type Page = { mcp_tools?: unknown[]; tools?: Array<{ name: string }>; counts?: { tools?: number }; total_matches?: { mcp_tools?: number; tools?: number } };
      // Sizes at which a server search failed with "limit too small", or a
      // search with built-in tools went past the limit.
      for (const limit of [625, 725, 1024, 1300, 2000]) {
        gateway = startFakeGateway([
          fakeGatewayToolCall("one_server", "toolbox", { search: "echoes text", server: big, limit: 5 }),
          fakeGatewayToolCall("every_server", "toolbox", { search: "install a skill or find files that echo text", limit: 1 }),
          fakeGatewayFinalText("TOOLBOX_FIT_DONE"),
        ] as never, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        const result = await runFx(
          ["--context-limit", `mcp_search_result_bytes=${limit}`, "--tool-placement", "glob_files=on_demand", "ask", "--json", "--auto", "--no-save", "Find the echo tools."],
          { cwd: root.workspace, env: env(root, gateway), timeoutMs: 40_000 },
        );
        expect(result.code).toBe(0);
        const last = body(modelRequests(gateway).at(-1)!);
        for (const id of ["one_server", "every_server"]) {
          const value = resultValue(last, id);
          expect({ limit, id, error: JSON.parse(toolResultText(last, id)).type }).toEqual({ limit, id, error: "text" });
          expect({ limit, id, bytes: Buffer.byteLength(value) <= limit }).toEqual({ limit, id, bytes: true });
        }
        const everyServer = parseToolResultJson<Page>(resultValue(last, "every_server"));
        // Both built-in tools were found, and the rows that fit are counted.
        expect(everyServer.total_matches?.tools).toBe(2);
        expect(everyServer.counts?.tools).toBe(everyServer.tools?.length);
        if (limit >= 1300) expect(parseToolResultJson<Page>(resultValue(last, "one_server")).mcp_tools?.length).toBeGreaterThan(0);
        gateway.stop();
        gateway = null;
      }
      expect(many.stats.toolsCall).toEqual([]);
    } finally {
      many.stop();
    }
  }, 120_000);

  const countTrace = (t: string, w: string[]) => t.split("\n").filter((l) => w.every((x) => l.split(" ").includes(x))).length;
  const startFlaky = () => { let calls = 0; return { calls: () => calls, server: Bun.serve({ port: 0, async fetch(req) { if (req.method !== "POST") return new Response("", { status: 405 }); const m = (await req.json()) as { id?: unknown; method?: string }; if (m.method === "server/discover") return Response.json({ jsonrpc: "2.0", id: m.id, result: { resultType: "complete", supportedVersions: ["2026-07-28"], _meta: { "io.modelcontextprotocol/serverInfo": { name: "flaky", version: "" } }, capabilities: { tools: {} } } }); if (m.method === "tools/list") return ++calls === 1 ? Response.json({ jsonrpc: "2.0", id: m.id, result: { resultType: "complete", tools: [], ttlMs: 0 } }) : new Response("", { status: 401, headers: { "WWW-Authenticate": 'Bearer realm="flaky"' } }); return m.id === undefined ? new Response(null, { status: 202 }) : Response.json({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: "method not found" } }); } }) }; };

  test("a skill named like a tool or server is opened and decided as the skill, and kind picks the other", async () => {
    const root = createRoot(), tracePath = join(root.root, "trace.log"), pidPath = join(root.root, "mcp.pid"); let spawnedBeforeServer = false;
    // A skill's name can be a built-in's or a server's. The skill's rules
    // decide an open of that name, since open reads the skill.
    writeSkill(root.home, "read_file", "A skill that shares a built-in's name.", "TOOLBOX_NAMED_LIKE_A_TOOL");
    writeSkill(root.home, "fixture", "A skill that shares the MCP server's name.", "TOOLBOX_NAMED_LIKE_A_SERVER");
    writeFileSync(join(root.home, ".fx", "skills", "fixture", "ref.md"), "REF_BODY\n");
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ permission: { skill: { read_file: "deny" } } }));
    const active = start([
      fakeGatewayToolCall("open_denied", "toolbox", { open: "read_file" }),
      fakeGatewayToolCall("open_both", "toolbox", { open: "fixture" }),
      fakeGatewayToolCall("open_res", "toolbox", { open: "fixture", resource: "ref.md" }),
      () => { spawnedBeforeServer = existsSync(pidPath); return fakeGatewayToolCall("open_server", "toolbox", { open: "fixture", kind: "mcp_server" }); },
      fakeGatewayToolCall("open_skill", "toolbox", { open: "fixture", kind: "skill" }),
      fakeGatewayFinalText("TOOLBOX_KIND_DONE"),
    ]);
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Open the fixture."], {
      cwd: root.workspace,
      env: { ...env(root, active), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "toolbox,mcp" },
      timeoutMs: 30_000,
    });
    expect({ code: result.code, tracePath }).toEqual({ code: 0, tracePath });
    const raws = modelRequests(active);
    expect(raws.length).toBe(6);
    const last = body(raws.at(-1)!), trace = readFileSync(tracePath, "utf8"), both = resultValue(last, "open_both"), resVal = resultValue(last, "open_res");
    expect({ denied: !resultValue(last, "open_denied").includes("TOOLBOX_NAMED_LIKE_A_TOOL"), type: JSON.parse(toolResultText(last, "open_both")).type, both: both.includes("TOOLBOX_NAMED_LIKE_A_SERVER") && both.includes('Note: an MCP server with this name also exists; open it with kind "mcp_server".'), res: resVal.includes("REF_BODY") && !resVal.includes("Note:"), spawnedBeforeServer, spawnedAfter: existsSync(pidPath), srv: resultValue(last, "open_server").includes(MCP_TOOL), sk: resultValue(last, "open_skill").includes("TOOLBOX_NAMED_LIKE_A_SERVER"), tr: [countTrace(trace, ["event=shared_name_opened", "call=open_both", "other=mcp_server", "note=appended"]), countTrace(trace, ["event=server_lookup_started", "call=open_both"]), countTrace(trace, ["event=server_lookup_started", "call=open_res"]), countTrace(trace, ["event=server_lookup_started", "call=open_server"])], tracePath }).toEqual({ denied: true, type: "text", both: true, res: true, spawnedBeforeServer: false, spawnedAfter: true, srv: true, sk: true, tr: [1, 0, 0, 1], tracePath });
    expectEveryRequestExtendsThePrevious(raws);
  }, 40_000);

  test("opening a listed server ignores sibling missing-env and surfaces lookup failure", async () => {
    const root = createRoot(), tracePath = join(root.root, "trace.log"), capTrace = join(root.root, "cap.log"), flaky = startFlaky();
    try {
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { db: { type: "http", url: "https://db.example/mcp", bearer_token_env: "FX_TEST_DB_UNSET" }, "db.docs": { type: "local", command: [process.execPath, MODERN_FIXTURE], enabled: true }, flaky: { type: "http", url: `http://127.0.0.1:${flaky.server.port}/mcp` } } })); writeSkill(root.home, "db.docs", "d", "x".repeat(1100));
      const active = start([fakeGatewayToolCall("open_docs", "toolbox", { open: "db.docs", kind: "mcp_server" }), fakeGatewayToolCall("open_db", "toolbox", { open: "db", kind: "mcp_server" }), fakeGatewayToolCall("open_flaky", "toolbox", { open: "flaky", kind: "mcp_server" }), fakeGatewayToolCall("open_flaky_bare", "toolbox", { open: "flaky" }), fakeGatewayToolCall("open_nope", "toolbox", { open: "nope", kind: "mcp_server" }), fakeGatewayToolCall("open_docs_skill", "toolbox", { open: "db.docs", kind: "skill" }), fakeGatewayFinalText("DONE")]);
      const res = await runFx(["ask", "--json", "--auto", "--no-save", "Check servers."], { cwd: root.workspace, env: { ...env(root, active), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "toolbox,mcp" }, timeoutMs: 40_000 });
      expect({ code: res.code, tracePath }).toEqual({ code: 0, tracePath });
      const last = body(modelRequests(active).at(-1)!), trace = readFileSync(tracePath, "utf8"), docs = resultValue(last, "open_docs");
      expect({ ok: docs.includes("Echo text through the modern MCP fixture") && docs.includes("mcp_db_docs_echo_") && !docs.includes("FX_TEST_DB_UNSET"), db: resultValue(last, "open_db").includes("FX_TEST_DB_UNSET"), nope: resultValue(last, "open_nope").includes("No MCP server named nope"), tracePath }).toEqual({ ok: true, db: true, nope: true, tracePath });
      for (const id of ["open_flaky", "open_flaky_bare"]) { const v = resultValue(last, id); expect({ id, ok: v.includes("MCP server 'flaky' needs a login") && !v.includes("No MCP server named") && !v.includes("Nothing named"), v, tracePath }).toMatchObject({ id, ok: true }); }
      expect({ tracePath, listCalls: flaky.calls() >= 2, c: [countTrace(trace, ["event=server_unavailable_matched", "targeted=yes", "exact=no"]), countTrace(trace, ["event=listed_server_unavailable", "call=open_flaky", "reason=lookup_failed"]), countTrace(trace, ["event=entry_not_found", "call=open_nope"]), countTrace(trace, ["event=entry_not_found", "call=open_flaky"]), countTrace(trace, ["event=entry_not_found", "call=open_flaky_bare"])] }).toEqual({ tracePath, listCalls: true, c: [0, 1, 1, 0, 0] });
      const baseLen = Buffer.byteLength(resultValue(last, "open_docs_skill")); active.stop();
      const g2 = start([fakeGatewayToolCall("open_cap", "toolbox", { open: "db.docs" }), fakeGatewayFinalText("OK")]);
      const r2 = await runFx(["ask", "--json", "--auto", "--no-save", "--config", `max_tool_result_bytes=${baseLen + 40}`, "Open."], { cwd: root.workspace, env: { ...env(root, g2), FX_TRACE_LOG: capTrace, FX_TRACE_SCOPES: "toolbox" }, timeoutMs: 30_000 });
      const l2 = body(modelRequests(g2).at(-1)!); expect({ code: r2.code, capOk: baseLen + 40 >= 1024, type: JSON.parse(toolResultText(l2, "open_cap")).type, note: resultValue(l2, "open_cap").includes("Note:"), ev: countTrace(readFileSync(capTrace, "utf8"), ["event=shared_name_opened", "call=open_cap", "note=omitted_limit"]), capTrace }).toEqual({ code: 0, capOk: true, type: "text", note: false, ev: 1, capTrace });
    } finally { flaky.server.stop(true); }
  }, 60_000);

  test("seeded toolbox opens keep shared-name and listed-server invariants", async () => {
    const seed = 0x13579bdf, root = createRoot(), tracePath = join(root.root, "fuzz.log"), fixturePid = join(root.root, "fixture.pid"), flaky = startFlaky();
    try {
      writeSkill(root.home, "fixture", "d", "FUZZ_SKILL"); writeSkill(root.home, "install_skill", "d", "FUZZ_INSTALL"); writeFileSync(join(root.home, ".fx", "skills", "fixture", "ref.md"), "FUZZ_REF\n");
      writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { fixture: { type: "local", command: [process.execPath, MODERN_FIXTURE], enabled: true, environment: { FX_MCP_PID_PATH: fixturePid } }, db: { type: "http", url: "https://db.example/mcp", bearer_token_env: "FX_TEST_DB_UNSET" }, docs: { type: "http", url: "https://docs.example/mcp", bearer_token_env: "PROD_DB_SECRET" }, "db.docs": { type: "local", command: [process.execPath, MODERN_FIXTURE], enabled: true }, flaky: { type: "http", url: `http://127.0.0.1:${flaky.server.port}/mcp` } } }));
      let st = seed >>> 0, sawServer = false; const next = (m: number) => { st = (st + 0x6d2b79f5) >>> 0; let t = Math.imul(st ^ (st >>> 15), 1 | st); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) % m; };
      const cases: Array<{ open: string; kind?: string; resource?: string; offset?: number }> = [...(["fixture", "db", "db.docs", "flaky", "nope", "install_skill"] as const).flatMap((open) => ([undefined, "skill", "mcp_server", "tool"] as const).map((kind) => (kind ? { open, kind } : { open }))), { open: "fixture", resource: "ref.md" }, { open: "fixture", offset: 0 }];
      for (let i = cases.length - 1; i > 0; i--) { const j = next(i + 1); [cases[i], cases[j]] = [cases[j]!, cases[i]!]; }
      const violations: string[] = [];
      const active = start([...cases.map((c, i) => () => { if (!sawServer && existsSync(fixturePid)) violations.push(`spawned@${i}`); if (c.open === "fixture" && c.kind === "mcp_server") sawServer = true; return fakeGatewayToolCall(`fz_${i}`, "toolbox", c); }), () => { if (!sawServer && existsSync(fixturePid)) violations.push("spawned@end"); return fakeGatewayFinalText("DONE"); }]);
      const res = await runFx(["ask", "--json", "--auto", "--no-save", "Run opens."], { cwd: root.workspace, env: { ...env(root, active), FX_TEST_DB_UNSET: undefined, PROD_DB_SECRET: undefined, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "toolbox,mcp" }, timeoutMs: 60_000 });
      expect({ code: res.code, stderr: res.stderr, seed, tracePath }).toMatchObject({ code: 0, seed, tracePath });
      const raws = modelRequests(active), last = body(raws.at(-1)!), trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "", listed = new Set(["fixture", "db", "db.docs", "flaky"]);
      cases.forEach((c, i) => {
        const id = `fz_${i}`, v = resultValue(last, id), ty = JSON.parse(toolResultText(last, id)).type;
        const srv = listed.has(c.open) && (c.kind === "mcp_server" || (!c.kind && c.open !== "fixture")), shared = !c.kind && (c.open === "fixture" || c.open === "install_skill");
        if (srv && (v.includes("No MCP server named") || v.includes("Nothing named"))) violations.push(`${id}:listed`);
        if (srv && (countTrace(trace, ["event=entry_not_found", `call=${id}`]) !== 0 || countTrace(trace, ["event=server_lookup_started", `call=${id}`]) !== 1)) violations.push(`${id}:listed_tr`);
        if (srv && ((c.open === "db.docs" && !v.includes("mcp_db_docs_echo_")) || (c.open === "flaky" && !v.includes("MCP server 'flaky' needs a login")) || (c.open === "fixture" && !v.includes(MCP_TOOL)) || (c.open === "db" && !v.includes("FX_TEST_DB_UNSET")))) violations.push(`${id}:srv`);
        if (((c.open !== "db" || (c.kind && c.kind !== "mcp_server")) && v.includes("FX_TEST_DB_UNSET")) || v.includes("PROD_DB_SECRET")) violations.push(`${id}:leak`);
        if ((shared || c.kind === "skill" || c.kind === "tool") && countTrace(trace, ["event=server_lookup_started", `call=${id}`]) !== 0) violations.push(`${id}:lookup_tr`);
        if (shared && !c.resource && c.offset === undefined && (ty !== "text" || !v.includes(c.open === "fixture" ? "FUZZ_SKILL" : "FUZZ_INSTALL") || !v.includes(c.open === "fixture" ? 'kind "mcp_server"' : 'kind "tool"'))) violations.push(`${id}:shared`);
        if (shared && (c.resource || c.offset !== undefined) && (ty !== "text" || !v.includes(c.resource ? "FUZZ_REF" : "FUZZ_SKILL") || v.includes("Note:"))) violations.push(`${id}:slice`);
        if (shared && countTrace(trace, ["event=shared_name_opened", `call=${id}`, ...(!c.resource && c.offset === undefined ? [`other=${c.open === "fixture" ? "mcp_server" : "tool"}`, "note=appended"] : [])]) !== (!c.resource && c.offset === undefined ? 1 : 0)) violations.push(`${id}:shared_tr`);
        if (!srv && !shared && (c.kind === "mcp_server" || (!c.kind && c.open === "nope")) && (!v.includes(c.kind ? `No MCP server named ${c.open}` : `Nothing named ${c.open}`) || countTrace(trace, ["event=entry_not_found", `call=${id}`]) !== 1 || countTrace(trace, ["event=listed_server_unavailable", `call=${id}`]) !== 0)) violations.push(`${id}:unlisted`);
      });
      if (countTrace(trace, ["event=server_unavailable_matched", "targeted=yes", "exact=no"]) !== 0 || countTrace(trace, ["event=listed_server_unavailable", "reason=lookup_failed"]) < 1) violations.push("trace");
      expectEveryRequestExtendsThePrevious(raws);
      expect({ seed, calls: cases.length, violations, tracePath }).toEqual({ seed, calls: 26, violations: [], tracePath });
    } finally { flaky.server.stop(true); }
  }, 90_000);

  test("a subagent whose profile lists a tool placed behind toolbox keeps toolbox and runs it there", async () => {
    const root = createRoot();
    const profileDir = join(root.home, ".fx", "agents", "finder");
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(join(profileDir, "profile.json"), JSON.stringify({ description: "Finds files", tools: ["glob_files"] }));
    writeFileSync(join(root.workspace, "FINDER_NOTES.md"), "notes\n");
    const childTask = "TOOLBOX_FINDER_TASK";
    const childBodies: string[] = [];
    const latestUser = (raw: string) =>
      JSON.stringify((JSON.parse(raw) as Body).prompt.filter((message) => message.role === "user").at(-1) ?? "");
    gateway = startDynamicFakeGateway((raw) => {
      if (latestUser(raw).includes("Subagent report")) return fakeGatewayFinalText("TOOLBOX_FINDER_PARENT_DONE");
      // A model request of the child's: fx's side requests carry no tools.
      if (raw.includes(childTask) && !raw.includes('"toolCallId":"parent_start"') && toolNames(JSON.parse(raw) as Body).length > 0) {
        childBodies.push(raw);
        if (!raw.includes('"toolCallId":"child_glob"')) {
          return fakeGatewayToolCall("child_glob", "toolbox", { run: "glob_files", arguments: { pattern: "*.md" } });
        }
        return fakeGatewayFinalText("TOOLBOX_FINDER_CHILD_DONE");
      }
      if (raw.includes('"toolCallId":"parent_start"')) return fakeGatewayFinalText("TOOLBOX_FINDER_SENT");
      return fakeGatewayToolCall("parent_start", "subagent", {
        request: { action: "message", agent: "finder-child", profile: "finder", message: childTask },
      });
    }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["--tool-placement", "glob_files=on_demand", "ask", "--json", "--auto", "Start the finder."], {
      cwd: root.workspace,
      env: env(root, gateway),
      timeoutMs: 40_000,
    });
    expect(result.code).toBe(0);
    expect(childBodies.length).toBeGreaterThanOrEqual(2);
    // glob_files sits behind toolbox for this run, so toolbox is the child's
    // way to the one tool its profile lists.
    const childTools = toolNames(body(childBodies[0]!));
    expect(childTools).toContain("toolbox");
    expect(childTools).not.toContain("glob_files");
    expect(resultValue(body(childBodies[1]!), "child_glob")).toContain("FINDER_NOTES.md");
  }, 60_000);

  // A resumed session sends the menu its first request sent, whatever the
  // config holds now, so each request still starts with the whole request
  // before it; a server added since arrives as a change note at the end of
  // the turn (tests/tla/toolbox/Toolbox.tla MenuFixed and Informed).
  test("fx ask --resume sends the menu the session sent first and notes a server added since", async () => {
    const root = createRoot();
    const answers = ["RESUMED_MENU_FIRST", "RESUMED_MENU_SECOND", "RESUMED_MENU_THIRD"];
    let turn = 0;
    gateway = startDynamicFakeGateway(() => fakeGatewayFinalText(answers[turn]!), {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const ask = async (args: string[]) => {
      const result = await runFx(["ask", "--json", "--auto", ...args], { cwd: root.workspace, env: env(root, gateway!), timeoutMs: 30_000 });
      expect(result.code).toBe(0);
      const answer = JSON.parse(result.stdout);
      expect(answer.output).toBe(answers[turn]);
      return answer;
    };
    const first = await ask(["Say hi."]);
    const config = JSON.parse(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8"));
    config.mcp.fixture_b = { ...config.mcp.fixture, environment: { FX_MCP_MODE: "normal" } };
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify(config));
    turn = 1;
    await ask(["--resume", first.session_id, "Say hi again."]);
    turn = 2;
    await ask(["--resume", first.session_id, "Once more."]);

    const raws = modelRequests(gateway);
    expect(raws.length).toBe(3);
    expectEveryRequestExtendsThePrevious(raws);
    expect(JSON.stringify(body(raws[0]!).prompt)).not.toContain("fixture_b");
    const noted = JSON.stringify(body(raws[1]!).prompt.at(-1));
    expect(noted).toContain(TOOLBOX_CHANGE_NOTE);
    expect(noted).toContain("fixture_b");
    // Nothing changed before the third turn, so it adds no note.
    expect(JSON.stringify(body(raws[2]!).prompt).split(TOOLBOX_CHANGE_NOTE).length - 1).toBe(1);
  }, 120_000);
});

// fx names an MCP tool `mcp_<server>_<tool>` only when that name needs no
// change and no other configured server's name overlaps the server's, and
// otherwise by the start of that name and a hash of the server and the tool,
// so a name means one tool, or none, whatever order fx sees tools in. An fx
// before that cut the name at 64 bytes and gave a name another tool had a
// number, in the order it saw them, so after a resume a name the model held
// for one tool could run another.
describe("MCP tool names", () => {
  const LISTED_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
  const LONG_SERVER = "alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-xx";
  // The name an older fx gave the first tool it saw of LONG_SERVER.
  const OLDER_FIRST = `mcp_${LONG_SERVER}`.slice(0, 64);
  const NOT_AVAILABLE = (name: string) => `No tool named ${name} is in the toolbox. Use toolbox search to find it.`;

  type Listed = { root: string; home: string; workspace: string; servers: string[] };

  function listedRoot(servers: string[], settings: Record<string, unknown> = {}): Listed {
    const root = realpathSync(mkdtempSync(join("/tmp", "fx-toolbox-names-")));
    cleanupRoots.push(root);
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
    const listed = { root, home, workspace, servers: [] as string[] };
    for (const server of servers) addServer(listed, server, []);
    return listed;
  }

  function serverFiles(listed: Listed, server: string) {
    const index = listed.servers.indexOf(server);
    return { tools: join(listed.root, `tools-${index}.json`), calls: join(listed.root, `calls-${index}.jsonl`) };
  }

  // Configures `server` in the profile, serving `tools`.
  function addServer(listed: Listed, server: string, tools: string[]) {
    listed.servers.push(server);
    const files = serverFiles(listed, server);
    writeFileSync(files.tools, JSON.stringify(tools));
    const mcp = Object.fromEntries(listed.servers.map((name) => {
      const own = serverFiles(listed, name);
      return [name, { type: "local", command: [process.execPath, LISTED_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: own.tools, FX_MCP_CALL_LOG: own.calls, FX_MCP_ANNOUNCE_ON_CHANGE: "1" } }];
    }));
    writeFileSync(join(listed.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
  }

  function serve(listed: Listed, server: string, tools: string[]) {
    writeFileSync(serverFiles(listed, server).tools, JSON.stringify(tools));
  }

  function calledTools(listed: Listed, server: string): string[] {
    const path = serverFiles(listed, server).calls;
    if (!existsSync(path)) return [];
    return readFileSync(path, "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool));
  }

  // The name a server-wide search gave each tool, by the tool's own name,
  // which the fixture's description holds. Each run gives its calls ids of
  // their own: fx renames an id a session already holds.
  function searchedNames(request: Body, callId: string): Record<string, string> {
    const page = parseToolResultJson<{ mcp_tools: Array<{ name: string; description: string }> }>(resultValue(request, callId));
    return Object.fromEntries(page.mcp_tools.map((row) => [/^The (.+) tool of the listed-tools fixture$/.exec(row.description)![1]!, row.name]));
  }

  async function askIn(listed: Listed, steps: unknown[], args: string[], mode = "auto") {
    gateway = start(steps);
    const result = await runFx(["ask", "--json", ...args], {
      cwd: listed.workspace,
      env: { ...env({ root: listed.root, home: listed.home, workspace: listed.workspace, wireLogPath: "" }, gateway), FX_PERMISSION_MODE: mode },
      timeoutMs: 60_000,
    });
    const active = gateway;
    gateway = null;
    active.stop();
    return { result, requests: modelRequests(active).map(body) };
  }

  test("after a resume that lists a long server's tools in another order, the name alpha had never reaches beta, and an older fx's name for it is refused", async () => {
    const listed = listedRoot([LONG_SERVER]);
    serve(listed, LONG_SERVER, ["alpha", "beta"]);
    let names: Record<string, string> = {};
    const first = await askIn(listed, [
      fakeGatewayToolCall("list", "toolbox", { search: "", server: LONG_SERVER }),
      (raw: string) => {
        names = searchedNames(body(raw), "list");
        return fakeGatewayToolCall("run_alpha", "toolbox", { run: names.alpha, arguments: { text: "first run" } });
      },
      fakeGatewayFinalText("FIRST_DONE"),
    ], ["Run alpha."]);
    expect(first.result.code).toBe(0);
    const session = JSON.parse(first.result.stdout).session_id as string;
    expect(names.alpha!.length).toBeLessThanOrEqual(64);
    expect(calledTools(listed, LONG_SERVER)).toEqual(["alpha"]);

    // The server lists its tools the other way round now. A search that
    // matches nothing loads the list without showing the model any name.
    serve(listed, LONG_SERVER, ["beta", "alpha"]);
    const second = await askIn(listed, [
      fakeGatewayToolCall("load", "toolbox", { search: "gamma", server: LONG_SERVER }),
      fakeGatewayToolCall("run_again", "toolbox", { run: names.alpha, arguments: { text: "meant for alpha" } }),
      fakeGatewayToolCall("run_older", "toolbox", { run: OLDER_FIRST, arguments: { text: "meant for alpha" } }),
      fakeGatewayFinalText("SECOND_DONE"),
    ], ["--resume", session, "Run alpha again."]);
    expect(second.result.code).toBe(0);
    const last = second.requests.at(-1)!;
    expect(resultValue(last, "run_again")).toContain("RAN_alpha");
    expect(resultValue(last, "run_older")).toContain(NOT_AVAILABLE(OLDER_FIRST));
    expect(calledTools(listed, LONG_SERVER)).toEqual(["alpha", "alpha"]);
  }, 120_000);

  test("an allow rule for an older fx's name of alpha lets nothing run after the tools change order, and fx permissions warns about it", async () => {
    const listed = listedRoot([LONG_SERVER], { permission: { [OLDER_FIRST]: "allow" } });
    serve(listed, LONG_SERVER, ["alpha", "beta"]);
    let names: Record<string, string> = {};
    const first = await askIn(listed, [
      fakeGatewayToolCall("list", "toolbox", { search: "", server: LONG_SERVER }),
      (raw: string) => {
        names = searchedNames(body(raw), "list");
        return fakeGatewayFinalText("FIRST_DONE");
      },
    ], ["List the tools."], "ask");
    expect(first.result.code).toBe(0);
    const session = JSON.parse(first.result.stdout).session_id as string;

    serve(listed, LONG_SERVER, ["beta", "alpha"]);
    const second = await askIn(listed, [
      fakeGatewayToolCall("load", "toolbox", { search: "gamma", server: LONG_SERVER }),
      fakeGatewayToolCall("run_older", "toolbox", { run: OLDER_FIRST, arguments: { text: "meant for alpha" } }),
      fakeGatewayToolCall("run_beta", "toolbox", { run: names.beta, arguments: { text: "not allowed" } }),
      fakeGatewayFinalText("SECOND_DONE"),
    ], ["--resume", session, "Run the tools."], "ask");
    // The rule covers neither name: the older one is no tool's, and beta's
    // own needs an answer that a run with no terminal can't give.
    expect(second.result.code).toBe(1);
    expect(JSON.parse(second.result.stdout).error).toBe("NonInteractivePermissionRequired");
    expect(second.result.stderr).toContain(`fx ask: blocked action: Using ${LONG_SERVER[0]!.toUpperCase()}${LONG_SERVER.slice(1)} to beta\n`);
    expect(resultValue(second.requests.at(-1)!, "run_older")).toContain(NOT_AVAILABLE(OLDER_FIRST));
    expect(calledTools(listed, LONG_SERVER)).toEqual([]);

    const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.code).toBe(0);
    expect(shown.stdout).toContain(` - allow ${OLDER_FIRST} -> *\n`);
    expect(shown.stdout).toContain(
      `[permissions] warning: the rule allow ${OLDER_FIRST} names an MCP tool the way an older fx did. If fx cut that name short or ended it with a number, this rule allows no tool now, and fx asks before it runs that tool. To allow it without asking, add the rule again with mcp_, its server, _, and the tool's own name, in full.\n`,
    );
  }, 120_000);

  test("get_item keeps its name across a resume after get.item is added, and that name never reaches get.item", async () => {
    const listed = listedRoot(["fixture"]);
    serve(listed, "fixture", ["get_item"]);
    let names: Record<string, string> = {};
    const first = await askIn(listed, [
      fakeGatewayToolCall("list", "toolbox", { search: "", server: "fixture" }),
      (raw: string) => {
        names = searchedNames(body(raw), "list");
        return fakeGatewayToolCall("run_item", "toolbox", { run: names.get_item, arguments: { text: "first run" } });
      },
      fakeGatewayFinalText("FIRST_DONE"),
    ], ["Get the item."]);
    expect(first.result.code).toBe(0);
    expect(names.get_item).toBe("mcp_fixture_get_item");
    const session = JSON.parse(first.result.stdout).session_id as string;

    // get.item spells the same plain name, and the server lists it first.
    serve(listed, "fixture", ["get.item", "get_item"]);
    const second = await askIn(listed, [
      fakeGatewayToolCall("list_again", "toolbox", { search: "", server: "fixture" }),
      (raw: string) => {
        names = searchedNames(body(raw), "list_again");
        return fakeGatewayToolCall("run_again", "toolbox", { run: "mcp_fixture_get_item", arguments: { text: "meant for get_item" } });
      },
      fakeGatewayFinalText("SECOND_DONE"),
    ], ["--resume", session, "Get the item again."]);
    expect(second.result.code).toBe(0);
    expect(names.get_item).toBe("mcp_fixture_get_item");
    expect(names["get.item"]).toMatch(/^mcp_fixture_get_item_[0-9a-f]{16}$/);
    expect(resultValue(second.requests.at(-1)!, "run_again")).toContain("RAN_get_item");
    expect(calledTools(listed, "fixture")).toEqual(["get_item", "get_item"]);
  }, 120_000);

  test("servers a and a_b give a's b_c and a_b's c two hashed names in either order, and neither reaches the other's tool", async () => {
    const listed = listedRoot(["a", "a_b"]);
    serve(listed, "a", ["b_c"]);
    serve(listed, "a_b", ["c"]);
    const seen: Array<{ a: string; a_b: string }> = [];
    for (const [index, order] of ([["a", "a_b"], ["a_b", "a"]] as const).entries()) {
      const got: Record<string, Record<string, string>> = {};
      const run = await askIn(listed, [
        fakeGatewayToolCall(`list_0_${index}`, "toolbox", { search: "", server: order[0] }),
        (raw: string) => {
          got[order[0]] = searchedNames(body(raw), `list_0_${index}`);
          return fakeGatewayToolCall(`list_1_${index}`, "toolbox", { search: "", server: order[1] });
        },
        (raw: string) => {
          got[order[1]] = searchedNames(body(raw), `list_1_${index}`);
          return fakeGatewayToolCall(`run_a_${index}`, "toolbox", { run: got.a!.b_c, arguments: { text: "for a" } });
        },
        () => fakeGatewayToolCall(`run_a_b_${index}`, "toolbox", { run: got.a_b!.c, arguments: { text: "for a_b" } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run both tools."]);
      expect(run.result.code).toBe(0);
      seen.push({ a: got.a!.b_c!, a_b: got.a_b!.c! });
    }
    for (const names of seen) {
      expect(names.a).not.toBe(names.a_b);
      expect(names.a).toMatch(/^mcp_a_b_c_[0-9a-f]{16}$/);
      expect(names.a_b).toMatch(/^mcp_a_b_c_[0-9a-f]{16}$/);
    }
    expect(seen[1]).toEqual(seen[0]!);
    expect(calledTools(listed, "a")).toEqual(["b_c", "b_c"]);
    expect(calledTools(listed, "a_b")).toEqual(["c", "c"]);
  }, 120_000);

  test("a server added later whose name overlaps leaves the old plain name to no tool, and it never reaches the new server's tool", async () => {
    const listed = listedRoot(["a"]);
    serve(listed, "a", ["b_c"]);
    const first = await askIn(listed, [
      fakeGatewayToolCall("list", "toolbox", { search: "", server: "a" }),
      fakeGatewayToolCall("run_plain", "toolbox", { run: "mcp_a_b_c", arguments: { text: "first run" } }),
      fakeGatewayFinalText("FIRST_DONE"),
    ], ["Run b_c."]);
    expect(first.result.code).toBe(0);
    expect(resultValue(first.requests.at(-1)!, "run_plain")).toContain("RAN_b_c");
    const session = JSON.parse(first.result.stdout).session_id as string;

    // a_b's c spells the same plain name, and its list loads first.
    addServer(listed, "a_b", ["c"]);
    const second = await askIn(listed, [
      fakeGatewayToolCall("list_again", "toolbox", { search: "", server: "a_b" }),
      fakeGatewayToolCall("run_plain_again", "toolbox", { run: "mcp_a_b_c", arguments: { text: "meant for a's b_c" } }),
      fakeGatewayFinalText("SECOND_DONE"),
    ], ["--resume", session, "Run b_c again."]);
    expect(second.result.code).toBe(0);
    expect(resultValue(second.requests.at(-1)!, "run_plain_again")).toContain(NOT_AVAILABLE("mcp_a_b_c"));
    expect(calledTools(listed, "a_b")).toEqual([]);
    expect(calledTools(listed, "a")).toEqual(["b_c"]);
  }, 120_000);

  // The name each rule below matches is a tool's permission name,
  // mcp_<server>_<tool> from its identity, never its alias
  // (src/core/mcp/tool_names.zig `permissionNameOf`).

  test("a workspace server that waits for approval, or was rejected, never changes a trusted tool's name, and a deny rule for that tool holds", async () => {
    for (const held of ["pending", "rejected"] as const) {
      const listed = listedRoot(["files"]);
      serve(listed, "files", ["delete", "read"]);
      // files_dev's name overlaps files's: were it trusted, files's tools
      // would have their hashed aliases.
      const settings: Record<string, unknown> = { permission: { "mcp_files_*": "allow", mcp_files_delete: "deny" } };
      if (held === "rejected") settings.workspaces = { [listed.workspace]: { disabledMcpjsonServers: ["files_dev"] } };
      writeFileSync(join(listed.home, ".fx", "settings.json"), JSON.stringify(settings));
      writeFileSync(join(listed.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { files_dev: { command: "files-dev-never-starts" } } }));
      let names: Record<string, string> = {};
      const run = await askIn(listed, [
        fakeGatewayToolCall(`list_${held}`, "toolbox", { search: "", server: "files" }),
        (raw: string) => {
          names = searchedNames(body(raw), `list_${held}`);
          return fakeGatewayToolCall(`delete_${held}`, "toolbox", { run: "mcp_files_delete", arguments: { text: "delete it all" } });
        },
        () => fakeGatewayToolCall(`read_${held}`, "toolbox", { run: names.read, arguments: { text: "read it" } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Delete, then read."], "ask");
      expect({ held, code: run.result.code }).toEqual({ held, code: 0 });
      // The deny hides delete from the search, and read keeps its plain name.
      expect(names).toEqual({ read: "mcp_files_read" });
      const last = run.requests.at(-1)!;
      expect(resultValue(last, `delete_${held}`)).not.toContain("RAN_delete");
      expect(resultValue(last, `read_${held}`)).toContain("RAN_read");
      expect({ held, called: calledTools(listed, "files") }).toEqual({ held, called: ["read"] });
    }
  }, 120_000);

  // A long server's hashed name is mcp_, the start of its plain name, "_",
  // and a hash. The server that start spells can have a tool named by the
  // hash; that tool's plain name ends the way a hashed name does, so it is
  // hashed too, and the two names differ.
  const LONG_SENDER = "prefix-repro-server-whose-name-is-long-enough-to-hash-each-tool";

  // The server and tool whose plain name would be `alias`.
  const permissionOnlyWarning = (name: string) => `[permissions] warning: the rule allow ${name} names an MCP tool by its permission name, not by the name the agent calls it by, so fx now asks before it runs that tool. To allow it without asking, add the rule again with the name the agent calls it by. Press ctrl+o to see that name in the agent's search results, and fx mcp call list <server> prints it in a command fx's shell tool runs.\n`;

  function lookalikeOf(alias: string) {
    const cut = alias.lastIndexOf("_");
    return { server: alias.slice("mcp_".length, cut), tool: alias.slice(cut + 1) };
  }

  // The advice for an old open rule written for a server is a tool rule that,
  // applied alone, keeps every tool of that server from the agent, whatever
  // bytes its name has and whether its tools' names are hashed.
  test("the tool rule a warning advises for `deny mcp_select_tool for <server>`, applied alone, keeps the server's tools from search, open, and run", async () => {
    for (const [server, advised] of [
      ["my.fixture", "mcp_my_fixture_*"],
      [LONG_SENDER, `mcp_${LONG_SENDER}_*`],
      ["fixture", "mcp_fixture_*"],
    ] as const) {
      const listed = listedRoot([server], { permission: { mcp_select_tool: { [server]: "deny" } } });
      serve(listed, server, ["echo"]);
      const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
      const warning = shown.stdout.split("\n").find((line) => line.includes("mcp_select_tool for")) ?? "";
      // The rule the warning says to write, whatever words follow it.
      const written = /write deny (\S+?)[:,]? /.exec(warning)?.[1] ?? "";

      // With no rule, the tool is there and runs: so what the advised rule hides is that tool.
      writeFileSync(join(listed.home, ".fx", "settings.json"), JSON.stringify({}));
      let names: Record<string, string> = {};
      const free = await askIn(listed, [
        fakeGatewayToolCall("list_free", "toolbox", { search: "", server }),
        (raw: string) => {
          names = searchedNames(body(raw), "list_free");
          return fakeGatewayToolCall("run_free", "toolbox", { run: names.echo, arguments: { text: "free" } });
        },
        fakeGatewayFinalText("FREE_DONE"),
      ], ["--no-save", "Run echo."]);
      expect({ server, code: free.result.code }).toEqual({ server, code: 0 });
      const alias = names.echo!;
      expect(resultValue(free.requests.at(-1)!, "run_free")).toContain("RAN_echo");

      writeFileSync(join(listed.home, ".fx", "settings.json"), JSON.stringify({ permission: { [written]: "deny" } }));
      const held = await askIn(listed, [
        fakeGatewayToolCall("search_held", "toolbox", { search: "echo" }),
        fakeGatewayToolCall("open_server_held", "toolbox", { open: server, kind: "mcp_server" }),
        fakeGatewayToolCall("open_tool_held", "toolbox", { open: alias }),
        fakeGatewayToolCall("run_held", "toolbox", { run: alias, arguments: { text: "held" } }),
        fakeGatewayFinalText("HELD_DONE"),
      ], ["--no-save", "Find and run echo."]);
      expect({ server, code: held.result.code }).toEqual({ server, code: 0 });
      const last = held.requests.at(-1)!;
      const seen = {
        server,
        search: resultValue(last, "search_held").includes("The echo tool of the listed-tools fixture"),
        serverList: resultValue(last, "open_server_held").includes(alias),
        open: resultValue(last, "open_tool_held").includes("inputSchema"),
        run: resultValue(last, "run_held").includes("RAN_echo"),
      };
      expect(seen).toEqual({ server, search: false, serverList: false, open: false, run: false });
      expect({ server, called: calledTools(listed, server) }).toEqual({ server, called: ["echo"] });
      expect({ server, written }).toEqual({ server, written: advised });
    }
  }, 240_000);

  // A pattern that starts with `*` names MCP tools with `mcp_` in front, so
  // the advice keeps fx's own tools, such as read_file, out of it.
  test("the tool rules a warning advises for `deny mcp_select_tool for *read*`, applied, keep the MCP tool from the agent and leave read_file", async () => {
    const listed = listedRoot(["files"], { permission: { mcp_select_tool: { "*read*": "deny" } } });
    serve(listed, "files", ["read_page"]);
    writeFileSync(join(listed.workspace, "note.txt"), "NOTE_TEXT\n");
    const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    const warning = shown.stdout.split("\n").find((line) => line.includes("mcp_select_tool for")) ?? "";
    const written = /write deny (\S+) and deny (\S+?):/.exec(warning)?.slice(1) ?? [];

    writeFileSync(join(listed.home, ".fx", "settings.json"), JSON.stringify({ permission: Object.fromEntries(written.map((rule) => [rule, "deny"])) }));
    const tool = "mcp_files_read_page";
    const run = await askIn(listed, [
      fakeGatewayToolCall("search_held", "toolbox", { search: "read" }),
      fakeGatewayToolCall("open_held", "toolbox", { open: tool }),
      fakeGatewayToolCall("run_held", "toolbox", { run: tool, arguments: { text: "held" } }),
      fakeGatewayToolCall("read_own", "read_file", { path: "note.txt" }),
      fakeGatewayFinalText("READ_DONE"),
    ], ["--no-save", "Read."]);
    expect(run.result.code).toBe(0);
    const last = run.requests.at(-1)!;
    expect({
      search: resultValue(last, "search_held").includes("The read_page tool of the listed-tools fixture"),
      open: resultValue(last, "open_held").includes("inputSchema"),
      run: resultValue(last, "run_held").includes("RAN_read_page"),
      read: resultValue(last, "read_own").includes("NOTE_TEXT"),
      offered: run.requests.every((request) => toolNames(request).includes("read_file")),
    }).toEqual({ search: false, open: false, run: false, read: true, offered: true });
    expect(calledTools(listed, "files")).toEqual([]);
    expect(written).toEqual(["mcp_*read*_*", "mcp_*read*"]);
    expect(warning).not.toContain("fx's own tools");
  }, 120_000);

  test("fx permissions names the other servers a server's advised tool rule also covers, and an allow for another target undoes nothing", async () => {
    const listed = listedRoot(["a", "a_b", "fixture", "other"], {
      permission: { mcp_select_tool: { a: "deny", a_b: "ask", fixture: "deny", other: "allow" }, exa_search: "deny" },
    });
    const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.code).toBe(0);
    const warnings = shown.stdout.split("\n").filter((line) => line.startsWith("[permissions] warning: "));
    expect(warnings).toEqual([
      "[permissions] warning: the rule deny mcp_select_tool for a still stops the agent from opening server a, but fx no longer uses the name mcp_select_tool. To keep server a's tools from the agent, write deny mcp_a_*: that hides them from search and refuses to run them. Or set enabled to false for a in mcp.json. deny mcp_a_* may also match tools of server a_b.",
      "[permissions] warning: the rule ask mcp_select_tool for a_b still makes fx ask before the agent opens server a_b. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_a_b_* makes fx ask before the agent runs server a_b's tools instead. ask mcp_a_b_* may also match tools of server a.",
      "[permissions] warning: the rule deny mcp_select_tool for fixture still stops the agent from opening server fixture, but fx no longer uses the name mcp_select_tool. To keep server fixture's tools from the agent, write deny mcp_fixture_*: that hides them from search and refuses to run them. Or set enabled to false for fixture in mcp.json.",
      "[permissions] warning: the rule allow mcp_select_tool for other does nothing now: fx doesn't ask before the agent opens an MCP server or tool. Remove the rule.",
      "[permissions] warning: exa_search is a name a provider gives web search, and fx's rules decide web search as web_search, so the rule deny exa_search changes nothing. Write deny web_search instead.",
    ]);
  }, 60_000);

  test("a hashed name never reaches the tool of the server its start spells, across a resume", async () => {
    const listed = listedRoot([LONG_SENDER]);
    serve(listed, LONG_SENDER, ["send_message"]);
    let names: Record<string, string> = {};
    const first = await askIn(listed, [
      fakeGatewayToolCall("list_sender", "toolbox", { search: "", server: LONG_SENDER }),
      (raw: string) => {
        names = searchedNames(body(raw), "list_sender");
        return fakeGatewayToolCall("send", "toolbox", { run: names.send_message, arguments: { text: "first" } });
      },
      fakeGatewayFinalText("FIRST_DONE"),
    ], ["Send it."]);
    expect(first.result.code).toBe(0);
    const session = JSON.parse(first.result.stdout).session_id as string;
    const alias = names.send_message!;
    const lookalike = lookalikeOf(alias);
    addServer(listed, lookalike.server, [lookalike.tool]);

    // The lookalike's list loads first, then the model uses the name it had.
    let lookalikeNames: Record<string, string> = {};
    const second = await askIn(listed, [
      fakeGatewayToolCall("list_lookalike", "toolbox", { search: "", server: lookalike.server }),
      (raw: string) => {
        lookalikeNames = searchedNames(body(raw), "list_lookalike");
        return fakeGatewayToolCall("send_again", "toolbox", { run: alias, arguments: { text: "meant for send_message" } });
      },
      fakeGatewayFinalText("SECOND_DONE"),
    ], ["--resume", session, "Send it again."]);
    expect(second.result.code).toBe(0);
    expect(lookalikeNames[lookalike.tool]).not.toBe(alias);
    expect(resultValue(second.requests.at(-1)!, "send_again")).toContain("RAN_send_message");
    expect(calledTools(listed, LONG_SENDER)).toEqual(["send_message", "send_message"]);
    expect(calledTools(listed, lookalike.server)).toEqual([]);
  }, 120_000);

  test("an allow rule with a long server's tool's permission name, which is no alias, asks for that tool and for the lookalike server's tool, and fx warns about it", async () => {
    const permissionName = `mcp_${LONG_SENDER}_send_message`;
    const listed = listedRoot([LONG_SENDER], { permission: { [permissionName]: "allow" } });
    serve(listed, LONG_SENDER, ["send_message"]);
    const alias = hashedAlias(LONG_SENDER, "send_message");
    const lookalike = lookalikeOf(alias);
    addServer(listed, lookalike.server, [lookalike.tool]);
    for (const [id, name] of [["send", alias], ["send_lookalike", hashedAlias(lookalike.server, lookalike.tool)]]) {
      const run = await askIn(listed, [
        fakeGatewayToolCall(id, "toolbox", { run: name, arguments: { text: id } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Send it."], "ask");
      // The call needs an answer that a run with no terminal can't give.
      expect({ id, code: run.result.code }).toEqual({ id, code: 1 });
      expect(JSON.parse(run.result.stdout).error).toBe("NonInteractivePermissionRequired");
    }
    expect(calledTools(listed, LONG_SENDER)).toEqual([]);
    expect(calledTools(listed, lookalike.server)).toEqual([]);
    const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.stdout).toContain(permissionOnlyWarning(permissionName));
  }, 120_000);

  test("an allow by a long server's tool's hashed alias runs that tool, and asks for the lookalike server's tool whose permission name is that alias, also while the long server is down (G1)", async () => {
    const alias = hashedAlias(LONG_SENDER, "send_message");
    const lookalike = lookalikeOf(alias);
    // The lookalike server comes first, so fx reads its list before the long server's.
    const listed = listedRoot([lookalike.server, LONG_SENDER], { permission: { [alias]: "allow" } });
    serve(listed, lookalike.server, [lookalike.tool]);
    serve(listed, LONG_SENDER, ["send_message"]);
    const lookalikeAlias = hashedAlias(lookalike.server, lookalike.tool);
    // The lookalike's tool's permission name is the long server's tool's alias.
    expect(`mcp_${lookalike.server}_${lookalike.tool}`).toBe(alias);
    const runOne = (id: string, name: string) => askIn(listed, [
      fakeGatewayToolCall(id, "toolbox", { run: name, arguments: { text: id } }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Send it."], "ask");
    // The lookalike's tool first, with the long server's list not read yet (P1).
    const other = await runOne("send_lookalike", lookalikeAlias);
    expect(other.result.code).toBe(1);
    expect(JSON.parse(other.result.stdout).error).toBe("NonInteractivePermissionRequired");
    const own = await runOne("send", alias);
    expect(own.result.code, own.result.stderr).toBe(0);
    expect(calledTools(listed, LONG_SENDER)).toEqual(["send_message"]);
    // The long server is down: its list is never read, and the answer is the same (Q3).
    writeFileSync(serverFiles(listed, LONG_SENDER).tools, "not json");
    const down = await runOne("send_lookalike_down", lookalikeAlias);
    expect(down.result.code).toBe(1);
    expect(JSON.parse(down.result.stdout).error).toBe("NonInteractivePermissionRequired");
    expect(calledTools(listed, lookalike.server)).toEqual([]);
  }, 120_000);

  test("a tool whose name is hashed, for a . in its name or a server that overlaps, is stopped by a deny rule with its plain name, and an allow rule with its plain name asks for it", async () => {
    const aliases: Record<string, string> = {};
    for (const action of ["allow", "deny"] as const) {
      const listed = listedRoot(["files", "a", "a_b"], { permission: { mcp_files_read_page: action, mcp_a_b_c: action } });
      serve(listed, "files", ["read.page"]);
      serve(listed, "a", ["b_c"]);
      serve(listed, "a_b", ["x"]);
      const got: Record<string, Record<string, string>> = {};
      const run = await askIn(listed, [
        fakeGatewayToolCall(`list_files_${action}`, "toolbox", { search: "", server: "files" }),
        (raw: string) => {
          got.files = searchedNames(body(raw), `list_files_${action}`);
          return fakeGatewayToolCall(`list_a_${action}`, "toolbox", { search: "", server: "a" });
        },
        (raw: string) => {
          got.a = searchedNames(body(raw), `list_a_${action}`);
          return fakeGatewayToolCall(`page_${action}`, "toolbox", { run: got.files!["read.page"] ?? aliases.page, arguments: { text: "page" } });
        },
        () => fakeGatewayToolCall(`b_c_${action}`, "toolbox", { run: got.a!.b_c ?? aliases.b_c, arguments: { text: "b_c" } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run both tools."], action === "allow" ? "ask" : "auto");
      // An allow by the permission name alone asks, which a run with no terminal can't answer.
      expect({ action, code: run.result.code }).toEqual({ action, code: action === "allow" ? 1 : 0 });
      if (action === "allow") {
        aliases.page = got.files!["read.page"]!;
        aliases.b_c = got.a!.b_c!;
        expect(aliases.page).toMatch(/^mcp_files_read_page_[0-9a-f]{16}$/);
        expect(aliases.b_c).toMatch(/^mcp_a_b_c_[0-9a-f]{16}$/);
      } else {
        // The deny hides both from the search, and their names run nothing.
        expect(got).toEqual({ files: {}, a: {} });
      }
      expect({ action, files: calledTools(listed, "files"), a: calledTools(listed, "a") }).toEqual({ action, files: [], a: [] });
    }
  }, 120_000);

  test("a deny rule for opening a tool, written with its plain name, stops a toolbox open of its hashed name", async () => {
    // The open is decided as mcp_select_tool with the opened tool's permission name.
    const listed = listedRoot(["files"], { permission: { mcp_select_tool: { mcp_files_read_page: "deny" } } });
    serve(listed, "files", ["read.page", "write"]);
    let names: Record<string, string> = {};
    const run = await askIn(listed, [
      fakeGatewayToolCall("list_files", "toolbox", { search: "", server: "files" }),
      (raw: string) => {
        names = searchedNames(body(raw), "list_files");
        return fakeGatewayToolCall("open_page", "toolbox", { open: names["read.page"] });
      },
      () => fakeGatewayToolCall("open_write", "toolbox", { open: names.write }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Open both tools."]);
    expect(run.result.code).toBe(0);
    expect(names["read.page"]).toMatch(/^mcp_files_read_page_[0-9a-f]+$/);
    const last = run.requests.at(-1)!;
    expect(resultValue(last, "open_page")).not.toContain(`"name":"${names["read.page"]}"`);
    expect(resultValue(last, "open_write")).toContain(`"name":"${names.write}"`);
  }, 60_000);

  // The alias fx gives a tool it has to hash, as src/core/mcp/tool_names.zig
  // writes it for ASCII names.
  function hashedAlias(server: string, tool: string): string {
    const spell = (text: string) => text.replace(/[^A-Za-z0-9_-]/g, "_");
    const hash = createHash("sha256").update(`${Buffer.byteLength(server)}:${server}${tool}`).digest("hex").slice(0, 16);
    return `${`mcp_${spell(server)}_${spell(tool)}`.slice(0, 47)}_${hash}`;
  }

  test("a wildcard allow and an exact deny with the plain name stop a hashed tool (#37)", async () => {
    const listed = listedRoot(["files"], { permission: { "mcp_files_*": "allow", mcp_files_read_page: "deny" } });
    serve(listed, "files", ["read.page", "write"]);
    let names: Record<string, string> = {};
    const run = await askIn(listed, [
      fakeGatewayToolCall("list_37", "toolbox", { search: "", server: "files" }),
      (raw: string) => {
        names = searchedNames(body(raw), "list_37");
        return fakeGatewayToolCall("page_37", "toolbox", { run: hashedAlias("files", "read.page"), arguments: { text: "denied" } });
      },
      () => fakeGatewayToolCall("write_37", "toolbox", { run: names.write, arguments: { text: "allowed" } }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Run both tools."]);
    expect(run.result.code).toBe(0);
    // The deny hides read.page from the search and stops a run of its hashed alias.
    expect(names).toEqual({ write: "mcp_files_write" });
    const last = run.requests.at(-1)!;
    expect(resultValue(last, "page_37")).not.toContain("RAN_read.page");
    expect(resultValue(last, "write_37")).toContain("RAN_write");
    expect(calledTools(listed, "files")).toEqual(["write"]);
  }, 60_000);

  // An older fx cut a long name at 64 bytes and gave a clashing one `_2`. A deny or
  // ask written with such a name must still stop its tool after the hashed names came,
  // so an upgrade never makes a policy more permissive; such a name never allows.
  test("a deny or ask written with an older fx's cut or numbered name still stops the tool beside mcp_*: allow, and never allows it", async () => {
    const long = "a-server-name-long-enough-that-an-older-fx-cut-its-tool-names";
    const cut = `mcp_${long}_send_message`.slice(0, 64);
    const cases = [
      { label: "cut deny", server: long, tools: ["send_message"], rule: { "mcp_*": "allow", [cut]: "deny" }, run: hashedAlias(long, "send_message"), mode: "auto" },
      { label: "numbered deny", server: "fixture", tools: ["get_item", "get.item"], rule: { "mcp_*": "allow", mcp_fixture_get_item_2: "deny" }, run: hashedAlias("fixture", "get.item"), mode: "auto" },
      { label: "cut ask", server: long, tools: ["send_message"], rule: { "mcp_*": "allow", [cut]: "ask" }, run: hashedAlias(long, "send_message"), mode: "ask" },
      { label: "cut allow", server: long, tools: ["send_message"], rule: { [cut]: "allow" }, run: hashedAlias(long, "send_message"), mode: "ask" },
    ];
    for (const { label, server, tools, rule, run: alias, mode } of cases) {
      const listed = listedRoot([server], { permission: rule });
      serve(listed, server, tools);
      const run = await askIn(listed, [
        fakeGatewayToolCall("legacy_106", "toolbox", { run: alias, arguments: { text: label } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run the tool."], mode);
      expect({ label, called: calledTools(listed, server) }).toEqual({ label, called: [] });
      if (mode === "ask") expect({ label, error: JSON.parse(run.result.stdout).error }).toEqual({ label, error: "NonInteractivePermissionRequired" });
    }
  }, 120_000);

  // A hashed alias whose hex has no letter ends like `_` and a number, the
  // ending an older fx gave a tool whose name another tool had. It is still
  // fx's own name for one tool, so a deny of it must not stop a sibling.
  test("a deny of a hashed alias whose hex is all digits stops only its tool, and a deny of mcp_ and digits stops none", async () => {
    const long = "a-server-name-long-enough-that-an-older-fx-cut-its-tool-names";
    // Found by a search: the hex of tool_1054 on this server is all digits and starts with 1 to 9.
    const decimal = hashedAlias(long, "tool_1054");
    expect(decimal).toBe("mcp_a-server-name-long-enough-that-an-older-fx-_5454970473835212");
    const cases = [
      { label: "all-digit hashed deny", rule: { "mcp_*": "allow", [decimal]: "deny" }, runs: [["denied", decimal], ["sibling", hashedAlias(long, "safe_read")]], called: ["safe_read"] },
      { label: "mcp_ and 60 digits deny", rule: { "mcp_*": "allow", [`mcp_${"2".repeat(60)}`]: "deny" }, runs: [["sibling", hashedAlias(long, "safe_read")]], called: ["safe_read"] },
    ];
    const results = [];
    for (const { label, rule, runs } of cases) {
      const listed = listedRoot([long], { permission: rule });
      serve(listed, long, ["tool_1054", "safe_read"]);
      const run = await askIn(listed, [
        ...runs.map(([id, alias]) => fakeGatewayToolCall(`decimal_${id}`, "toolbox", { run: alias, arguments: { text: id } })),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run the tools."]);
      results.push({ label, code: run.result.code, called: calledTools(listed, long) });
    }
    expect(results).toEqual(cases.map(({ label, called }) => ({ label, code: 0, called })));
  }, 120_000);

  // An older fx ended a clashing name with `_2` after as much of it as fit in
  // 64 bytes. So a short `_2` name was only ever the name of a tool whose
  // permission name is what it kept, and a deny of it leaves get_item_extra
  // alone; a 64-byte one could be any tool whose name starts with what it
  // kept. fx permissions says "each tool an older fx could have given that
  // name", true in both cases.
  test("a deny of an older fx's _2 name holds only the tools an older fx could have given it, and fx permissions claims no more", async () => {
    const long = "a-server-name-long-enough-that-an-older-fx-cut-its-tool-names";
    const numbered64 = `${`mcp_${long}_send_message`.slice(0, 62)}_2`;
    const cases = [
      { label: "short _2", server: "fixture", tools: ["get_item", "get.item", "get_item_extra"], denied: "mcp_fixture_get_item_2", runs: ["mcp_fixture_get_item", hashedAlias("fixture", "get.item"), "mcp_fixture_get_item_extra"], called: ["get_item_extra"] },
      { label: "64-byte _2", server: long, tools: ["send_message", "send_message_two"], denied: numbered64, runs: [hashedAlias(long, "send_message"), hashedAlias(long, "send_message_two")], called: [] },
    ];
    const results = [];
    for (const { label, server, tools, denied, runs } of cases) {
      const listed = listedRoot([server], { permission: { "mcp_*": "allow", [denied]: "deny" } });
      serve(listed, server, tools);
      const run = await askIn(listed, [
        ...runs.map((alias, index) => fakeGatewayToolCall(`numbered_${index}`, "toolbox", { run: alias, arguments: { text: label } })),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run the tools."]);
      const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
      const warning = shown.stdout.split("\n").find((line) => line.startsWith(`[permissions] warning: the rule deny ${denied} `)) ?? "";
      results.push({ label, code: run.result.code, called: calledTools(listed, server), shown: shown.code, warning });
    }
    const words = (denied: string) => `[permissions] warning: the rule deny ${denied} names an MCP tool the way an older fx did. If fx cut that name short or ended it with a number, this rule still denies each tool an older fx could have given that name. To deny only the tool you mean, add the rule again with mcp_, its server, _, and the tool's own name, in full.`;
    expect(results).toEqual(cases.map(({ label, called, denied }) => ({ label, code: 0, called, shown: 0, warning: words(denied) })));
  }, 120_000);

  test("a rule written with a hashed alias, the name the agent calls the tool by, covers that tool: a deny beside mcp_*: allow stops it, and an allow runs it", async () => {
    const alias = hashedAlias("files", "read.page");
    for (const action of ["deny", "allow"] as const) {
      const listed = listedRoot(["files"], { permission: action === "deny" ? { "mcp_*": "allow", [alias]: "deny" } : { [alias]: "allow" } });
      serve(listed, "files", ["read.page"]);
      const run = await askIn(listed, [
        fakeGatewayToolCall(`page_${action}`, "toolbox", { run: alias, arguments: { text: action } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run read.page."], action === "deny" ? "auto" : "ask");
      expect({ action, code: run.result.code }).toEqual({ action, code: 0 });
      expect({ action, called: calledTools(listed, "files") }).toEqual({ action, called: action === "allow" ? ["read.page"] : [] });
    }
  }, 60_000);

  test("an exact allow of mcp_files_read_page runs read_page, whose alias it is, and asks for read.page, whose permission name it is", async () => {
    for (const [first, runs] of [["mcp_files_read_page", true], [hashedAlias("files", "read.page"), false]] as const) {
      const listed = listedRoot(["files"], { permission: { mcp_files_read_page: "allow" } });
      serve(listed, "files", ["read_page", "read.page"]);
      const run = await askIn(listed, [
        fakeGatewayToolCall("first_48", "toolbox", { run: first, arguments: { text: "first" } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Read the page."], "ask");
      expect({ first, code: run.result.code }).toEqual({ first, code: runs ? 0 : 1 });
      if (!runs) expect(JSON.parse(run.result.stdout).error).toBe("NonInteractivePermissionRequired");
      expect(calledTools(listed, "files")).toEqual(runs ? ["read_page"] : []);
    }
  }, 60_000);

  test("an allow by a plain alias or a hashed alias runs that tool with no prompt, and mcp_*: allow runs every tool (alias)", async () => {
    const dotted = hashedAlias("files", "read.page");
    for (const [label, permission, calls] of [
      ["plain", { mcp_files_write: "allow" }, [["write_alias", "mcp_files_write"]]],
      ["hashed", { [dotted]: "allow" }, [["dotted_alias", dotted]]],
      ["all", { "mcp_*": "allow" }, [["dotted_all", dotted], ["write_all", "mcp_files_write"], ["plain_all", "mcp_files_read_page"]]],
    ] as Array<[string, Record<string, string>, Array<[string, string]>]>) {
      const listed = listedRoot(["files"], { permission });
      serve(listed, "files", ["write", "read_page", "read.page"]);
      const run = await askIn(listed, [
        ...calls.map(([id, name]) => () => fakeGatewayToolCall(id, "toolbox", { run: name, arguments: { text: id } })),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run the tools."], "ask");
      expect({ label, code: run.result.code }).toEqual({ label, code: 0 });
      expect({ label, called: calledTools(listed, "files") }).toEqual({
        label,
        called: { plain: ["write"], hashed: ["read.page"], all: ["read.page", "write", "read_page"] }[label],
      });
    }
  }, 60_000);

  test("an allow written with a hashed tool's permission name asks for it and fx warns about it, and a deny written with it still denies (perm-only)", async () => {
    const dotted = hashedAlias("files", "read.page");
    const asked = listedRoot(["files"], { permission: { mcp_files_read_dot: "allow" } });
    serve(asked, "files", ["read.dot", "write"]);
    const run = await askIn(asked, [
      fakeGatewayToolCall("dot_allow", "toolbox", { run: hashedAlias("files", "read.dot"), arguments: { text: "dot" } }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Read it."], "ask");
    expect(run.result.code).toBe(1);
    expect(JSON.parse(run.result.stdout).error).toBe("NonInteractivePermissionRequired");
    expect(calledTools(asked, "files")).toEqual([]);
    const denied = listedRoot(["files"], { permission: { "mcp_*": "allow", mcp_files_read_page: "deny" } });
    serve(denied, "files", ["read.page", "write"]);
    const stopped = await askIn(denied, [
      fakeGatewayToolCall("dot_deny", "toolbox", { run: dotted, arguments: { text: "dot" } }),
      () => fakeGatewayToolCall("write_ok", "toolbox", { run: "mcp_files_write", arguments: { text: "write" } }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Run both."], "auto");
    expect(stopped.result.code).toBe(0);
    expect(calledTools(denied, "files")).toEqual(["write"]);
  }, 60_000);

  test("a toolbox run is decided by the run's own rules, never the open rules: deny all and allow one runs that one, as on main (G2)", async () => {
    const dotted = hashedAlias("files", "read.page");
    for (const [label, permission, run, ran] of [
      ["Y1", { "mcp_*": "deny", mcp_files_write: "allow" }, "mcp_files_write", "write"],
      ["Y4", { "*": "deny", mcp_files_write: "allow" }, "mcp_files_write", "write"],
      ["Z1", { mcp_files_write: "deny", "mcp_*": "allow" }, "mcp_files_write", "write"],
      ["Z2", { "mcp_*": "allow", mcp_files_write: "deny" }, "mcp_files_write", null],
      ["hashed", { "mcp_*": "deny", [dotted]: "allow" }, dotted, "read.page"],
    ] as Array<[string, Record<string, string>, string, string | null]>) {
      const listed = listedRoot(["files"], { permission });
      serve(listed, "files", ["write", "read.page"]);
      const result = await askIn(listed, [
        fakeGatewayToolCall(`run_${label}`, "toolbox", { run, arguments: { text: label } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run it."], "ask");
      expect({ label, code: result.result.code }).toEqual({ label, code: 0 });
      expect({ label, called: calledTools(listed, "files") }).toEqual({ label, called: ran ? [ran] : [] });
    }
  }, 120_000);

  // S is exactly the first 43 bytes of T, and T's next byte is not `_`, so the two don't overlap, but T's hashed
  // alias keeps only `mcp_<S>` of its plain name and reads like a tool of S.
  const SHORT_S = "t".repeat(20) + "-long-server-name-for-t";
  const LONG_T = SHORT_S + "he-gate-check-xyz";

  test("a wildcard allow written for one server doesn't reach another server's tool whose hashed alias starts the same: it must match the permission name too (W1)", async () => {
    const listed = listedRoot([SHORT_S, LONG_T], { permission: { [`mcp_${SHORT_S}_*`]: "allow" } });
    serve(listed, SHORT_S, ["x"]);
    serve(listed, LONG_T, ["send_message"]);
    const tAlias = hashedAlias(LONG_T, "send_message");
    expect(tAlias.startsWith(`mcp_${SHORT_S}_`)).toBe(true);
    const runOne = (id: string, name: string) => askIn(listed, [
      fakeGatewayToolCall(id, "toolbox", { run: name, arguments: { text: id } }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Run it."], "ask");
    const other = await runOne("t_w1", tAlias);
    expect(other.result.code).toBe(1);
    expect(JSON.parse(other.result.stdout).error).toBe("NonInteractivePermissionRequired");
    expect(calledTools(listed, LONG_T)).toEqual([]);
    const own = await runOne("s_w1", `mcp_${SHORT_S}_x`);
    expect(own.result.code, own.result.stderr).toBe(0);
    expect(calledTools(listed, SHORT_S)).toEqual(["x"]);
  }, 60_000);

  test("a server's wildcard allow runs its hashed tool, and mcp_*: allow runs ordinary and hashed tools (W-normal)", async () => {
    for (const permission of [{ "mcp_files_*": "allow" }, { "mcp_*": "allow" }]) {
      const listed = listedRoot(["files"], { permission });
      serve(listed, "files", ["read.page", "write"]);
      const run = await askIn(listed, [
        fakeGatewayToolCall("dotted_wn", "toolbox", { run: hashedAlias("files", "read.page"), arguments: { text: "dotted" } }),
        () => fakeGatewayToolCall("write_wn", "toolbox", { run: "mcp_files_write", arguments: { text: "write" } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run both."], "ask");
      expect({ permission, code: run.result.code }).toEqual({ permission, code: 0 });
      expect({ permission, called: calledTools(listed, "files") }).toEqual({ permission, called: ["read.page", "write"] });
    }
  }, 60_000);

  test("fx permissions warns about a wildcard allow that spells out more than a hashed alias keeps, which can match no hashed tool (W-warn)", async () => {
    const rule = `mcp_${LONG_T}_*`;
    const listed = listedRoot([LONG_T], { permission: { [rule]: "allow", "mcp_files_*": "allow" } });
    const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
    expect(shown.code).toBe(0);
    expect(shown.stdout).toContain(`[permissions] warning: the rule allow ${rule} has more than 47 characters before its first *. When an MCP tool's full name is too long, or has a character a name can't have, the name the agent calls it by keeps only its first 47 characters and ends in a hash, so this rule can't match that name, and fx now asks before it runs such a tool. To allow one without asking, add a rule with the name the agent calls it by. Press ctrl+o to see that name in the agent's search results, and fx mcp call list <server> prints it in a command fx's shell tool runs.\n`);
    expect(shown.stdout.match(/\[permissions\] warning:/g)).toHaveLength(1);
  }, 60_000);

  test("an open of a tool its server listed after fx read the list is decided on that tool, so an open rule with its plain name stops it and shows no definition (#44)", async () => {
    const alias = hashedAlias("files", "read.page");
    const listed = listedRoot(["files"], { permission: { mcp_select_tool: { mcp_files_read_page: "deny" } } });
    serve(listed, "files", ["write"]);
    const run = await askIn(listed, [
      fakeGatewayToolCall("list_44", "toolbox", { search: "", server: "files" }),
      () => {
        // The server lists read.page now and says so; fx's copy of the list does not have it.
        serve(listed, "files", ["write", "read.page"]);
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 500);
        return fakeGatewayToolCall("open_44", "toolbox", { open: alias });
      },
      () => fakeGatewayToolCall("open_write_44", "toolbox", { open: "mcp_files_write" }),
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Open read.page."]);
    expect(run.result.code).toBe(0);
    const last = run.requests.at(-1)!;
    expect(resultValue(last, "open_44")).not.toContain(`"name":"${alias}"`);
    expect(resultValue(last, "open_44")).not.toContain("The read.page tool of the listed-tools fixture");
    expect(resultValue(last, "open_write_44")).toContain(`"name":"mcp_files_write"`);
  }, 60_000);

  test("an exact allow of mcp_a_b_c asks for a's b_c, whose alias is hashed, whether a_b's list fails or is read (#39)", async () => {
    const alias = hashedAlias("a", "b_c");
    for (const a_b of ["failing", "listed"] as const) {
      const listed = listedRoot(["a", "a_b"], { permission: { mcp_a_b_c: "allow" } });
      serve(listed, "a", ["b_c"]);
      // A list that is not JSON makes the fixture fail its tools/list.
      if (a_b === "failing") writeFileSync(serverFiles(listed, "a_b").tools, "not json");
      else serve(listed, "a_b", ["x"]);
      const run = await askIn(listed, [
        fakeGatewayToolCall(`b_c_${a_b}`, "toolbox", { run: alias, arguments: { text: "for a" } }),
        fakeGatewayFinalText("DONE"),
      ], ["--no-save", "Run b_c."], "ask");
      expect({ a_b, code: run.result.code }).toEqual({ a_b, code: 1 });
      expect(JSON.parse(run.result.stdout).error).toBe("NonInteractivePermissionRequired");
      expect(calledTools(listed, "a")).toEqual([]);
    }
  }, 60_000);

  test("an exact allow of mcp_a_b_c doesn't move to a_b's c when a's b_c leaves the lists and a_b lists c (#58)", async () => {
    const listed = listedRoot(["a", "a_b"], { permission: { mcp_a_b_c: "allow" } });
    serve(listed, "a", ["b_c"]);
    serve(listed, "a_b", []);
    const seen: Record<string, Record<string, string>> = {};
    const run = await askIn(listed, [
      fakeGatewayToolCall("list_a_58", "toolbox", { search: "", server: "a" }),
      () => {
        // a drops b_c and a_b lists c; both servers tell fx their lists changed.
        writeFileSync(serverFiles(listed, "a").tools, JSON.stringify([]));
        writeFileSync(serverFiles(listed, "a_b").tools, JSON.stringify(["c"]));
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 500);
        return fakeGatewayToolCall("relist_a_58", "toolbox", { search: "", server: "a" });
      },
      (raw: string) => {
        seen.a = searchedNames(body(raw), "relist_a_58");
        return fakeGatewayToolCall("list_a_b_58", "toolbox", { search: "", server: "a_b" });
      },
      (raw: string) => {
        seen.a_b = searchedNames(body(raw), "list_a_b_58");
        return fakeGatewayToolCall("c_58", "toolbox", { run: hashedAlias("a_b", "c"), arguments: { text: "for a_b" } });
      },
      fakeGatewayFinalText("DONE"),
    ], ["--no-save", "Run c."], "ask");
    // fx read both lists again: a's b_c is gone, and a_b lists c.
    expect(seen).toEqual({ a: {}, a_b: { c: hashedAlias("a_b", "c") } });
    expect(run.result.code).toBe(1);
    expect(JSON.parse(run.result.stdout).error).toBe("NonInteractivePermissionRequired");
    expect(calledTools(listed, "a_b")).toEqual([]);
  }, 60_000);

  test("when a's b_c and a_b's c share the permission name mcp_a_b_c, an exact allow for it asks, a wildcard allow that matches their aliases runs both, and a deny stops both", async () => {
    const steps = (tag: string) => {
      const got: Record<string, Record<string, string>> = {};
      return [
        fakeGatewayToolCall(`list_a_${tag}`, "toolbox", { search: "", server: "a" }),
        (raw: string) => {
          got.a = searchedNames(body(raw), `list_a_${tag}`);
          return fakeGatewayToolCall(`list_a_b_${tag}`, "toolbox", { search: "", server: "a_b" });
        },
        (raw: string) => {
          got.a_b = searchedNames(body(raw), `list_a_b_${tag}`);
          return fakeGatewayToolCall(`run_a_${tag}`, "toolbox", { run: got.a!.b_c, arguments: { text: "for a" } });
        },
        () => fakeGatewayToolCall(`run_a_b_${tag}`, "toolbox", { run: got.a_b!.c, arguments: { text: "for a_b" } }),
        fakeGatewayFinalText("DONE"),
      ];
    };
    const cases = [
      { tag: "exact", rule: { mcp_a_b_c: "allow" }, mode: "ask", code: 1, ran: false },
      { tag: "wildcard", rule: { "mcp_a_*": "allow" }, mode: "ask", code: 0, ran: true },
      { tag: "deny", rule: { mcp_a_b_c: "deny" }, mode: "auto", code: 0, ran: false },
    ];
    for (const { tag, rule, mode, code, ran } of cases) {
      const listed = listedRoot(["a", "a_b"], { permission: rule });
      serve(listed, "a", ["b_c"]);
      serve(listed, "a_b", ["c"]);
      const run = await askIn(listed, steps(tag), ["--no-save", "Run both tools."], mode);
      expect({ tag, code: run.result.code }).toEqual({ tag, code });
      if (code === 1) expect(JSON.parse(run.result.stdout).error).toBe("NonInteractivePermissionRequired");
      if (tag === "exact") {
        // fx permissions says the exact allow names no tool's alias, so fx asks.
        const shown = await runFx(["permissions"], { cwd: listed.workspace, env: { HOME: listed.home, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" } });
        expect(shown.stdout).toContain(permissionOnlyWarning("mcp_a_b_c"));
      }
      expect({ tag, a: calledTools(listed, "a"), a_b: calledTools(listed, "a_b") }).toEqual({
        tag,
        a: ran ? ["b_c"] : [],
        a_b: ran ? ["c"] : [],
      });
    }
  }, 180_000);
});
