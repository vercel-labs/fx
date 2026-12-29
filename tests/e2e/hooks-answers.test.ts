// What a hook answers, and what the user then sees, in a real `fx ask` turn.
// Each test proves one row of area A of the hooks behavior list, with its ID in the name.
import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { expectHookRan, HOOK_TIMEOUT, HookWorld, type HookRun } from "./hook-harness";
import { spawnFx } from "./fx-spawn";
import { childExited } from "./fixtures/wait-helpers";
import { liveProcessGroupPids, pidWrittenTo, processAlive, signalProcess } from "./process-alive";
import { rootSessionIds, savedText } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  shellQuote,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const REASON = "rm is not allowed here";
const MCP_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");

let world: HookWorld;
const worlds: HookWorld[] = [];
afterEach(() => {
  const all = new Set([world, ...worlds]);
  worlds.length = 0;
  for (const w of all) w?.cleanup();
});

function fresh(settings?: Record<string, unknown>): HookWorld {
  world = new HookWorld(settings);
  worlds.push(world);
  return world;
}

const runTool = () => [fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("done")];
const readNote = () => [fakeGatewayToolCall("call_1", "read_file", { path: "note.txt" }), fakeGatewayFinalText("done")];

function writeNote(w: HookWorld): void {
  writeFileSync(join(w.workspace, "note.txt"), "hello note\n");
}

function hookInput(run: HookRun): Record<string, any> {
  return JSON.parse(run.stdin) as Record<string, any>;
}

function expectHookNotRun(w: HookWorld, id: string): void {
  const times = w.runsOf(id).length;
  expect(times, `fx started the hook "${id}" ${times} times; it must not run`).toBe(0);
}

function expectBaseFields(input: Record<string, any>, event: string, w: HookWorld): void {
  expect(input.hook_event_name).toBe(event);
  expect(typeof input.session_id).toBe("string");
  expect(input.session_id.length).toBeGreaterThan(0);
  expect(input.cwd).toBe(w.workspace);
}

// The text of tool call `callId`'s result in a model request, or null when the request holds none.
function toolResultText(body: string, callId: string): string | null {
  const parsed = JSON.parse(body) as { prompt?: Array<{ content?: unknown }> };
  const part = (parsed.prompt ?? [])
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  if (!part) return null;
  const output = part.output as { value?: unknown } | undefined;
  if (!output) return JSON.stringify(part);
  return typeof output.value === "string" ? output.value : JSON.stringify(output);
}

describe("[dev-experiment:hooks] what a hook answers", () => {
  test("[A00] control: with no hook, the tool runs", async () => {
    world = new HookWorld();
    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.messages).toEqual([]);
  }, HOOK_TIMEOUT);

  test("[A01] a deny stops the tool, and the person and the model get the reason", async () => {
    world = new HookWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: world.answers("no-rm", { decision: "deny", reason: REASON }) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "no-rm");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.bodies[1]).toContain(REASON);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A02] a hook that prints nothing changes nothing", async () => {
    world = new HookWorld();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "look", tool: "shell", command: world.script("look") }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "look");
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.messages).toEqual([]);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A03] a hook that prints only spaces and line breaks changes nothing", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "blanks", tool: "shell", command: world.script("blanks", "printf '  \\n\\t \\n'") }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "blanks");
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.messages).toEqual([]);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A04] a hook allow runs a tool that would need a person, with no question", async () => {
    const settings = { experimental: { hooks: true }, permission_mode: "ask", sandbox: "none" };
    const control = fresh(settings);
    const refused = await control.ask("Make the file.", runTool(), { flags: [] });
    expect(refused.code).toBe(1);
    expect(refused.json?.error).toBe("NonInteractivePermissionRequired");
    expect(existsSync(control.toolRan)).toBe(false);

    world = fresh(settings);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "ok", tool: "shell", command: world.answers("ok", { decision: "allow" }) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool(), { flags: [] });
    expectHookRan(world, "ok");
    expect(turn.code, turn.stderr).toBe(0);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.messages).toEqual([]);
  }, HOOK_TIMEOUT);

  test("[A05] a hook allow does not run a tool when a deny rule matches", async () => {
    const settings = { experimental: { hooks: true }, permission_mode: "auto", permission: { bash: "deny" }, sandbox: "none" };
    const control = fresh(settings);
    const plain = await control.ask("Make the file.", runTool(), { flags: [] });
    expect(plain.code, plain.stderr).toBe(0);
    expect(existsSync(control.toolRan)).toBe(false);
    const ruleResult = toolResultText(plain.bodies[1]!, "call_1");
    expect(ruleResult, "the deny rule left no tool result for the model").not.toBeNull();

    world = fresh(settings);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "ok", tool: "shell", command: world.answers("ok", { decision: "allow" }) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool(), { flags: [] });
    expectHookRan(world, "ok");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
    expect(toolResultText(turn.bodies[1]!, "call_1")).toBe(ruleResult);
    expect(turn.messages.join("\n")).not.toContain("blocked shell");
  }, HOOK_TIMEOUT);

  test("[A05] in full access an allowing hook makes fx no stricter: the deny rule stays ignored", async () => {
    const settings = { experimental: { hooks: true }, permission: { bash: "deny" }, sandbox: "none" };
    world = fresh(settings);
    const plain = await world.ask("Make the file.", runTool());
    expect(plain.code, plain.stderr).toBe(0);
    expect(existsSync(world.toolRan), "full access ignores a deny rule without a hook").toBe(true);

    world = fresh(settings);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "ok", tool: "shell", command: world.answers("ok", { decision: "allow" }) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "ok");
    expect(existsSync(world.toolRan)).toBe(true);
  }, HOOK_TIMEOUT);

  test("[A06] a hook allow still needs a person when an ask rule matches", async () => {
    world = fresh({ experimental: { hooks: true }, permission_mode: "auto", permission: { bash: "ask" }, sandbox: "none" });
    world.writeOwn({ hooks: { PreToolUse: [{ id: "ok", tool: "shell", command: world.answers("ok", { decision: "allow" }) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool(), { flags: [] });
    expectHookRan(world, "ok");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.code).toBe(1);
    expect(turn.json?.error).toBe("NonInteractivePermissionRequired");
  }, HOOK_TIMEOUT);

  test("[A07] an allow and a deny together stop the tool, in both orders", async () => {
    for (const order of [["allower", "denier"], ["denier", "allower"]]) {
      const w = fresh();
      const entries = order.map((id) => id === "allower"
        ? { id, tool: "shell", command: w.answers(id, { decision: "allow" }) }
        : { id, tool: "shell", command: w.answers(id, { decision: "deny", reason: REASON }) });
      w.writeOwn({ hooks: { PreToolUse: entries } });
      await w.trust();
      const turn = await w.ask("Make the file.", runTool());
      expectHookRan(w, "allower");
      expectHookRan(w, "denier");
      expect(existsSync(w.toolRan)).toBe(false);
      expect(turn.code, turn.stderr).toBe(0);
    }
  }, HOOK_TIMEOUT);

  test("[A08] two denies stop the tool, and at least one reason shows", async () => {
    const reasons = ["first deny reason", "second deny reason"];
    world = fresh();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "deny-one", tool: "shell", command: world.answers("deny-one", { decision: "deny", reason: reasons[0] }) },
          { id: "deny-two", tool: "shell", command: world.answers("deny-two", { decision: "deny", reason: reasons[1] }) },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "deny-one");
    expectHookRan(world, "deny-two");
    expect(existsSync(world.toolRan)).toBe(false);
    const shown = turn.messages.join("\n");
    expect(shown).toContain("blocked shell");
    expect(reasons.some((reason) => shown.includes(reason))).toBe(true);
  }, HOOK_TIMEOUT);

  test("[A09] a hook for shell does not run for another tool", async () => {
    world = fresh();
    const written = join(world.workspace, "written.txt");
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "shell-only", tool: "shell", command: world.script("shell-only") },
          { id: "watcher", tool: "write_file", command: world.script("watcher") },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Write it.", [
      fakeGatewayToolCall("call_1", "write_file", { path: written, content: "written" }),
      fakeGatewayFinalText("done"),
    ]);
    expectHookNotRun(world, "shell-only");
    expectHookRan(world, "watcher");
    expect(existsSync(written)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A10] a tool list runs for both named tools and not a third", async () => {
    world = fresh();
    writeNote(world);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "two-tools", tool: ["shell", "read_file"], command: world.script("two-tools") }] } });
    await world.trust();
    const turn = await world.ask("Run three tools.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayToolCall("call_2", "read_file", { path: "note.txt" }),
      fakeGatewayToolCall("call_3", "glob_files", { pattern: "*.txt" }),
      fakeGatewayFinalText("done"),
    ]);
    const runs = expectHookRan(world, "two-tools", 2);
    expect(runs.map((run) => hookInput(run).tool_name).sort()).toEqual(["read_file", "shell"]);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  // MCP tools have two names: the alias that the model calls, which names one tool, and the permission name, which
  // several tools can have. An fx before hashed aliases cut a long name at 64 bytes and gave a clashing one `_2`.
  function serveMcp(w: HookWorld, servers: Record<string, string[]>): (server: string) => string[] {
    const calls = (server: string) => join(w.top, `calls-${server}.jsonl`);
    const mcp: Record<string, unknown> = {};
    for (const [server, tools] of Object.entries(servers)) {
      const listed = join(w.top, `tools-${server}.json`);
      writeFileSync(listed, JSON.stringify(tools));
      mcp[server] = { type: "local", command: [process.execPath, MCP_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: listed, FX_MCP_CALL_LOG: calls(server) } };
    }
    writeFileSync(join(w.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
    return (server) => existsSync(calls(server)) ? readFileSync(calls(server), "utf8").split("\n").filter(Boolean).map((line) => String(JSON.parse(line).tool)) : [];
  }

  function hashedAlias(server: string, tool: string): string {
    const spell = (text: string) => text.replace(/[^A-Za-z0-9_-]/g, "_");
    const hash = createHash("sha256").update(`${Buffer.byteLength(server)}:${server}${tool}`).digest("hex").slice(0, 16);
    return `${`mcp_${spell(server)}_${spell(tool)}`.slice(0, 47)}_${hash}`;
  }

  const runMcp = (alias: string) => [fakeGatewayToolCall("call_1", "toolbox", { run: alias, arguments: { text: "a" } }), fakeGatewayFinalText("done")];
  const SHORT_SERVER = "t".repeat(20) + "-long-server-name-for-t";
  const LONG_SERVER = SHORT_SERVER + "he-gate-check-xyz";

  for (const [name, tool, servers, server, called, run, allowed] of [
    ["its exact name", "mcp_files_read_page", { files: ["read_page", "read.page"] }, "files", "read_page", "mcp_files_read_page", true],
    ["another tool with the same permission name", "mcp_files_read_page", { files: ["read_page", "read.page"] }, "files", "read.page", hashedAlias("files", "read.page"), false],
    ["its hashed name", hashedAlias("files", "read.page"), { files: ["read_page", "read.page"] }, "files", "read.page", hashedAlias("files", "read.page"), true],
    ["a pattern for its server", `mcp_${SHORT_SERVER}_*`, { [SHORT_SERVER]: ["x"], [LONG_SERVER]: ["send_message"] }, SHORT_SERVER, "x", `mcp_${SHORT_SERVER}_x`, true],
    ["a pattern for a server whose name starts the same", `mcp_${SHORT_SERVER}_*`, { [SHORT_SERVER]: ["x"], [LONG_SERVER]: ["send_message"] }, LONG_SERVER, "send_message", hashedAlias(LONG_SERVER, "send_message"), false],
  ] as Array<[string, string, Record<string, string[]>, string, string, string, boolean]>) {
    test(`[A43] an allow for ${name} ${allowed ? "runs" : "does not run"} the MCP tool without a question`, async () => {
      world = fresh();
      const calls = serveMcp(world, servers);
      world.writeOwn({ hooks: { PreToolUse: [{ id: "allow-one", tool, command: world.answers("allow-one", { decision: "allow" }) }] } });
      await world.trust();
      const turn = await world.ask("Run the tool.", runMcp(run), { flags: ["--no-save"], env: { FX_PERMISSION_MODE: "ask" } });
      expectHookRan(world, "allow-one");
      expect(calls(server)).toEqual(allowed ? [called] : []);
      expect(turn.code, turn.stderr).toBe(allowed ? 0 : 1);
      if (!allowed) expect(turn.json?.error).toBe("NonInteractivePermissionRequired");
    }, HOOK_TIMEOUT);
  }

  const CUT_SERVER = "a-server-name-long-enough-that-an-older-fx-cut-its-tool-names";
  for (const [name, tool, server, tools, called] of [
    ["cut", `mcp_${CUT_SERVER}_send_message`.slice(0, 64), CUT_SERVER, ["send_message"], "send_message"],
    ["numbered", "mcp_fixture_get_item_2", "fixture", ["get_item", "get.item"], "get.item"],
    ["cut and numbered", `${`mcp_${CUT_SERVER}_send_message`.slice(0, 62)}_2`, CUT_SERVER, ["send_message"], "send_message"],
  ] as Array<[string, string, string, string[], string]>) {
    test(`[A44] a deny written with a name an older fx ${name} still stops the MCP tool, and an allow does not count`, async () => {
      world = fresh({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
      const calls = serveMcp(world, { [server]: tools });
      const run = () => runMcp(hashedAlias(server, called));
      const post = world.script("after");
      world.writeOwn({
        hooks: {
          PreToolUse: [{ id: "older", tool, command: world.answers("older", { decision: "deny", reason: "older name" }) }],
          PostToolUse: [{ id: "after", tool, command: post }],
        },
      });
      await world.trust();
      await world.ask("Run the tool.", run(), { flags: ["--auto", "--no-save"] });
      expectHookRan(world, "older");
      expect(calls(server)).toEqual([]);

      world.writeOwn({ hooks: { PostToolUse: [{ id: "after", tool, command: post }] } });
      const allowed = await world.ask("Run the tool.", run(), { flags: ["--auto", "--no-save"] });
      expect(allowed.code, allowed.stderr).toBe(0);
      expect(calls(server)).toEqual([called]);
      expectHookRan(world, "after");

      writeFileSync(join(world.home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
      world.writeOwn({ hooks: { PreToolUse: [{ id: "allow-older", tool, command: world.answers("allow-older", { decision: "allow" }) }] } });
      await world.trust();
      const asked = await world.ask("Run the tool.", run(), { flags: ["--no-save"], env: { FX_PERMISSION_MODE: "ask" } });
      expectHookRan(world, "allow-older");
      expect(asked.json?.error).toBe("NonInteractivePermissionRequired");
      expect(calls(server)).toEqual([called]);
    }, HOOK_TIMEOUT);
  }

  test("[A11] a tool pattern for an MCP server runs for that server's tools only", async () => {
    world = fresh({ experimental: { hooks: true }, permission: { "mcp_*": "allow" } });
    const demoFile = join(world.top, "demo-tools.json");
    const otherFile = join(world.top, "other-tools.json");
    const demoCalls = join(world.top, "demo-calls.jsonl");
    const otherCalls = join(world.top, "other-calls.jsonl");
    writeFileSync(demoFile, JSON.stringify(["ping"]));
    writeFileSync(otherFile, JSON.stringify(["pong"]));
    writeFileSync(join(world.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: {
        demo: { type: "local", command: [process.execPath, MCP_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: demoFile, FX_MCP_CALL_LOG: demoCalls } },
        other: { type: "local", command: [process.execPath, MCP_FIXTURE], enabled: true, environment: { FX_MCP_TOOLS_FILE: otherFile, FX_MCP_CALL_LOG: otherCalls } },
      },
    }));
    const written = join(world.workspace, "written.txt");
    world.writeOwn({ hooks: { PreToolUse: [{ id: "mcp-demo", tool: "mcp_demo_*", command: world.script("mcp-demo") }] } });
    await world.trust();
    const turn = await world.ask("Run the tools.", [
      fakeGatewayToolCall("call_1", "toolbox", { run: "mcp_demo_ping", arguments: { text: "a" } }),
      fakeGatewayToolCall("call_2", "toolbox", { run: "mcp_other_pong", arguments: { text: "b" } }),
      fakeGatewayToolCall("call_3", "write_file", { path: written, content: "written" }),
      fakeGatewayFinalText("done"),
    ]);
    const runs = expectHookRan(world, "mcp-demo");
    expect(String(hookInput(runs[0]!).tool_name)).toStartWith("mcp_demo_");
    expect(readFileSync(demoCalls, "utf8")).toContain('"tool":"ping"');
    expect(readFileSync(otherCalls, "utf8")).toContain('"tool":"pong"');
    expect(existsSync(written)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A12] a hook with no tool key runs for every tool", async () => {
    world = fresh();
    writeNote(world);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "every-tool", command: world.script("every-tool") }] } });
    await world.trust();
    const turn = await world.ask("Use two tools.", [
      fakeShellRun("call_1", `touch '${world.toolRan}'`),
      fakeGatewayToolCall("call_2", "read_file", { path: "note.txt" }),
      fakeGatewayFinalText("done"),
    ]);
    const runs = expectHookRan(world, "every-tool", 2);
    expect(runs.map((run) => hookInput(run).tool_name).sort()).toEqual(["read_file", "shell"]);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A13] a PreToolUse hook gets exactly the documented top-level fields", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "check-input", tool: "shell", command: world.script("check-input") }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    const runs = expectHookRan(world, "check-input");
    const input = hookInput(runs[0]!);
    expect(Object.keys(input).sort()).toEqual(["cwd", "hook_event_name", "session_id", "tool_input", "tool_name", "tool_use_id"]);
    expect(input.hook_event_name).toBe("PreToolUse");
    expect(typeof input.session_id).toBe("string");
    expect(input.session_id.length).toBeGreaterThan(0);
    expect(input.cwd).toBe(world.workspace);
    expect(input.tool_use_id).toBe("call_1");
    expect(input.tool_name).toBe("shell");
    expect(input.tool_input.command).toBe(`touch '${world.toolRan}'`);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A14] two hooks on one event get the same bytes on stdin", async () => {
    world = fresh();
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "same-a", tool: "shell", command: world.script("same-a") },
          { id: "same-b", tool: "shell", command: world.script("same-b") },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    const a = expectHookRan(world, "same-a");
    const b = expectHookRan(world, "same-b");
    expect(a[0]!.stdin.length).toBeGreaterThan(0);
    expect(a[0]!.stdin).toBe(b[0]!.stdin);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A15] three one-second hooks run at the same time, and the wait is under two seconds", async () => {
    world = fresh();
    const ids = ["slow-1", "slow-2", "slow-3"];
    world.writeOwn({ hooks: { PreToolUse: ids.map((id) => ({ id, tool: "shell", command: world.script(id, "sleep 1") })) } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    const runs = ids.flatMap((id) => expectHookRan(world, id));
    for (const run of runs) {
      expect(run.end, `hook ${run.id} did not finish`).not.toBeNull();
      expect(run.end! - run.start).toBeGreaterThanOrEqual(900);
    }
    const wait = Math.max(...runs.map((run) => run.end!)) - Math.min(...runs.map((run) => run.start));
    expect(wait).toBeLessThan(2000);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A16] ten hooks run with no more than eight at the same moment, and all ten run", async () => {
    world = fresh();
    const ids = Array.from({ length: 10 }, (_, index) => `ten-${index}`);
    world.writeOwn({ hooks: { PreToolUse: ids.map((id) => ({ id, tool: "shell", command: world.script(id, "sleep 1") })) } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    const runs = ids.flatMap((id) => expectHookRan(world, id));
    for (const run of runs) expect(run.end, `hook ${run.id} did not finish`).not.toBeNull();
    let maxAtOnce = 0;
    for (const run of runs) {
      const active = runs.filter((other) => other.start <= run.start && (other.end === null || other.end > run.start));
      maxAtOnce = Math.max(maxAtOnce, active.length);
    }
    expect(maxAtOnce).toBeLessThanOrEqual(8);
    expect(maxAtOnce).toBeGreaterThan(1);
    expect(existsSync(world.toolRan)).toBe(true);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A17] a PostToolUse hook adds context, and the tool result does not change", async () => {
    const context = "POST-NOTE-CTX-17";
    const control = fresh();
    writeNote(control);
    const plain = await control.ask("Read the note.", readNote());
    expect(plain.code, plain.stderr).toBe(0);
    expect(plain.bodies).toHaveLength(2);
    const expectedResult = toolResultText(plain.bodies[1]!, "call_1");
    expect(expectedResult, "the control request has no tool result").not.toBeNull();
    expect(plain.bodies[1]).not.toContain(context);

    const hooked = fresh();
    writeNote(hooked);
    hooked.writeOwn({ hooks: { PostToolUse: [{ id: "post-note", tool: "read_file", command: hooked.answers("post-note", { additional_context: context }) }] } });
    await hooked.trust();
    const turn = await hooked.ask("Read the note.", readNote());
    expectHookRan(hooked, "post-note");
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.bodies[1]).toContain(context);
    expect(toolResultText(turn.bodies[1]!, "call_1")).toBe(expectedResult);
  }, HOOK_TIMEOUT);

  test("[A18] a PostToolUse hook runs for a failed tool and gets tool_result", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PostToolUse: [{ id: "after-fail", tool: "shell", command: world.script("after-fail") }] } });
    await world.trust();
    const turn = await world.ask("Fail.", [fakeShellRun("call_1", "echo FAIL_MARK >&2; exit 3"), fakeGatewayFinalText("done")]);
    const runs = expectHookRan(world, "after-fail");
    const input = hookInput(runs[0]!);
    expect(input.hook_event_name).toBe("PostToolUse");
    expect(input.tool_name).toBe("shell");
    expect(input.tool_result, "PostToolUse did not get tool_result").toBeDefined();
    expect(JSON.stringify(input.tool_result)).toContain("FAIL_MARK");
    expect(turn.bodies[1]).toContain("FAIL_MARK");
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A19] a hook that denies the tool stops the PostToolUse hook", async () => {
    world = fresh();
    world.writeOwn({
      hooks: {
        PreToolUse: [{ id: "no-rm", tool: "shell", command: world.answers("no-rm", { decision: "deny", reason: REASON }) }],
        PostToolUse: [{ id: "after", tool: "shell", command: world.script("after") }],
      },
    });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "no-rm");
    expectHookNotRun(world, "after");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.messages).toEqual([`Hook no-rm blocked shell: ${REASON}`]);
  }, HOOK_TIMEOUT);

  test("[A20] a UserPromptSubmit deny sends no model request and shows the reason", async () => {
    const reason = "no prompts about that";
    world = fresh();
    world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "prompt-guard", command: world.answers("prompt-guard", { decision: "deny", reason }) }] } });
    await world.trust();
    const turn = await world.ask("Say hello.", [fakeGatewayFinalText("never sent")]);
    expectHookRan(world, "prompt-guard");
    expect(turn.bodies).toHaveLength(0);
    expect(turn.messages.join("\n")).toContain(reason);
  }, HOOK_TIMEOUT);

  test("[A21] a UserPromptSubmit hook adds context to the first model request", async () => {
    const context = "PROMPT-NOTE-CTX-21";
    const prompt = "hello hooks";
    world = fresh();
    world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "prompt-note", command: world.answers("prompt-note", { additional_context: context }) }] } });
    await world.trust();
    const turn = await world.ask(prompt, [fakeGatewayFinalText("hello")]);
    expectHookRan(world, "prompt-note");
    expect(turn.bodies).toHaveLength(1);
    expect(turn.bodies[0]).toContain(context);
    expect(turn.bodies[0]).toContain(prompt);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A22] a Stop hook that continues once makes the agent go on with the reason", async () => {
    const reason = "KEEP-GOING-22";
    world = fresh();
    const marker = join(world.top, "stop-once-ran");
    const answer = JSON.stringify({ decision: "continue", reason });
    world.writeOwn({ hooks: { Stop: [{ id: "once-stop", command: world.script("once-stop", `if [ ! -e '${marker}' ]; then touch '${marker}'; printf '%s' '${answer}'; fi`) }] } });
    await world.trust();
    const turn = await world.ask("Say hi.", [fakeGatewayFinalText("first reply"), fakeGatewayFinalText("second reply")]);
    expectHookRan(world, "once-stop", 2);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.bodies[1]).toContain(reason);
    expect(turn.json?.final_output ?? "").toContain("second reply");
  }, HOOK_TIMEOUT);

  test("[A23] a Stop hook that always continues goes on three times and then ends", async () => {
    world = fresh();
    world.writeOwn({ hooks: { Stop: [{ id: "loop-stop", command: world.answers("loop-stop", { decision: "continue", reason: "KEEP-GOING-23" }) }] } });
    await world.trust();
    const turn = await world.ask("Say hi.", [1, 2, 3, 4].map((n) => fakeGatewayFinalText(`reply ${n}`)));
    expectHookRan(world, "loop-stop", 3);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies).toHaveLength(4);
    expect(turn.json?.final_output ?? "").toContain("reply 4");
  }, HOOK_TIMEOUT);

  test("[A24] continuation_active is false on the first Stop run and true on the next two", async () => {
    world = fresh();
    world.writeOwn({ hooks: { Stop: [{ id: "stop-three", command: world.answers("stop-three", { decision: "continue", reason: "GO-ON-24" }) }] } });
    await world.trust();
    const turn = await world.ask("Say hi.", [1, 2, 3, 4].map((n) => fakeGatewayFinalText(`reply ${n}`)));
    const runs = expectHookRan(world, "stop-three", 3);
    expect(runs.map((run) => hookInput(run).continuation_active)).toEqual([false, true, true]);
    expect(turn.bodies).toHaveLength(4);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A25] a SessionStart hook adds context to the first model request", async () => {
    const context = "START-NOTE-CTX-25";
    world = fresh();
    world.writeOwn({ hooks: { SessionStart: [{ id: "start-note", command: world.answers("start-note", { additional_context: context }) }] } });
    await world.trust();
    const turn = await world.ask("First prompt.", [fakeGatewayFinalText("first reply")]);
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "start-note");
    expect(turn.bodies.length).toBeGreaterThanOrEqual(1);
    expect(turn.bodies[0]).toContain(context);
    expect(turn.bodies[0]).toContain("First prompt.");
  }, HOOK_TIMEOUT);

  test("[A39] what a hook adds stays in the conversation, also after a resume", async () => {
    const texts = ["KEEP-SESSION-39", "KEEP-PROMPT-39", "KEEP-TOOL-39"];
    world = fresh();
    world.writeOwn({
      hooks: {
        SessionStart: [{ id: "keep-session", command: world.answers("keep-session", { additional_context: texts[0] }) }],
        UserPromptSubmit: [{
          id: "keep-prompt",
          command: world.script("keep-prompt", `if grep -q 'First prompt' "$INPUT"; then printf '%s' '{"additional_context":"${texts[1]}"}'; fi`),
        }],
        PostToolUse: [{ id: "keep-tool", command: world.answers("keep-tool", { additional_context: texts[2] }) }],
      },
    });
    await world.trust();
    const counts = (body: string) => texts.map((text) => body.split(text).length - 1);
    const first = await world.ask("First prompt.", [fakeShellRun("keep_call", "true"), fakeGatewayFinalText("first reply")]);
    expect(first.code, first.stderr).toBe(0);
    expect(first.bodies.map(counts)).toEqual([[1, 1, 0], [1, 1, 1]]);
    const id = first.json!.session_id!;
    for (const prompt of ["Second prompt.", "Third prompt."]) {
      const next = await world.ask(prompt, [fakeGatewayFinalText("reply")], { flags: ["--yolo", "--resume", id] });
      expect(next.code, next.stderr).toBe(0);
      expect(next.bodies.map(counts), prompt).toEqual([[1, 1, 1]]);
    }
    expectHookRan(world, "keep-session");
  }, HOOK_TIMEOUT);

  test("[A26] a resumed session does not run the SessionStart hook", async () => {
    world = fresh();
    world.writeOwn({ hooks: { SessionStart: [{ id: "start-once", command: world.script("start-once") }] } });
    await world.trust();
    const first = await world.ask("First prompt.", [fakeGatewayFinalText("first reply")]);
    expect(first.code, first.stderr).toBe(0);
    expectHookRan(world, "start-once");
    const sessionId = first.json?.session_id;
    expect(typeof sessionId).toBe("string");
    expect(sessionId).not.toBe("");
    const second = await world.ask("Second prompt.", [fakeGatewayFinalText("second reply")], { flags: ["--yolo", "--resume", sessionId!] });
    expect(second.code, second.stderr).toBe(0);
    expect(second.bodies).toHaveLength(1);
    expectHookRan(world, "start-once");
  }, HOOK_TIMEOUT);

  test("[A27] fx ask --no-save runs SessionStart and PreToolUse with a non-empty session ID", async () => {
    world = fresh();
    world.writeOwn({
      hooks: {
        SessionStart: [{ id: "start-run", command: world.script("start-run") }],
        PreToolUse: [{ id: "tool-run", tool: "shell", command: world.script("tool-run") }],
      },
    });
    await world.trust();
    const toolEnv = join(world.workspace, "tool-env");
    const turn = await world.ask(
      "Make the file.",
      [fakeShellRun("call_1", `touch '${world.toolRan}'; env > '${toolEnv}'`), fakeGatewayFinalText("done")],
      { flags: ["--yolo", "--no-save"] },
    );
    const start = expectHookRan(world, "start-run")[0]!;
    const tool = expectHookRan(world, "tool-run")[0]!;
    expect(existsSync(world.toolRan)).toBe(true);
    const startInput = hookInput(start);
    const toolInput = hookInput(tool);
    expect(startInput.hook_event_name).toBe("SessionStart");
    expect(toolInput.hook_event_name).toBe("PreToolUse");
    for (const input of [startInput, toolInput]) {
      expect(typeof input.session_id).toBe("string");
      expect(input.session_id.length).toBeGreaterThan(0);
    }
    expect(startInput.session_id).toBe(toolInput.session_id);
    expect(turn.code, turn.stderr).toBe(0);
    const saved = Array.from(new Bun.Glob(`**/*${startInput.session_id}*`).scanSync({ cwd: join(world.home, ".fx"), dot: true, onlyFiles: false }));
    expect(saved, "--no-save must save nothing with this session ID").toEqual([]);
    // Only the hooks get the ID of a run that saves no session.
    expect(turn.headers.length).toBeGreaterThan(0);
    for (const sent of [...turn.headers, ...turn.bodies]) expect(sent, "the model must not get the ID").not.toContain(startInput.session_id);
    expect(readFileSync(toolEnv, "utf8"), "a tool's program must not get the ID").not.toContain(startInput.session_id);
  }, HOOK_TIMEOUT);

  test("[A28] 12,000 characters of context reach the model as the first 10,000, with the exact cut message", async () => {
    const big = "a".repeat(10000) + "b" + "c".repeat(1999);
    world = fresh();
    world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "big-context", command: world.answers("big-context", { additional_context: big }) }] } });
    await world.trust();
    const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
    expectHookRan(world, "big-context");
    expect(turn.bodies.length).toBeGreaterThanOrEqual(1);
    expect(turn.bodies[0]).toContain("a".repeat(10000));
    expect(turn.bodies[0]).not.toContain("a".repeat(10000) + "b");
    expect(turn.messages).toContain("Hook big-context: its text was cut to 10,000 characters.");
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A28] 12,000 characters of deny reason reach the model as the first 10,000, with the exact cut message", async () => {
    const reason = "r".repeat(10000) + "s" + "t".repeat(1999);
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "big-reason", tool: "shell", command: world.answers("big-reason", { decision: "deny", reason }) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "big-reason");
    expect(existsSync(world.toolRan)).toBe(false);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.bodies[1]).toContain("r".repeat(10000));
    expect(turn.bodies[1]).not.toContain("r".repeat(10000) + "s");
    expect(turn.messages).toContain("Hook big-reason: its text was cut to 10,000 characters.");
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A29] a known secret in a tool input reaches the hook masked", async () => {
    const secretBody = "Q".repeat(36);
    const secret = ["s", "k"].join("") + "-" + secretBody;
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "view-input", tool: "shell", command: world.script("view-input") }] } });
    await world.trust();
    const turn = await world.ask("Run it.", [fakeShellRun("call_1", `touch '${world.toolRan}'; printf '%s' '${secret}'`), fakeGatewayFinalText("done")]);
    const runs = expectHookRan(world, "view-input");
    expect(existsSync(world.toolRan)).toBe(true);
    expect(runs[0]!.stdin).not.toContain(secretBody);
    expect(runs[0]!.stdin).toContain("[redacted]");
    expect(hookInput(runs[0]!).tool_input.command).toContain("[redacted]");
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A30] a hook allow does not write a protected control file", async () => {
    world = fresh({ experimental: { hooks: true }, permission_mode: "auto", sandbox: "none" });
    const settingsPath = join(world.home, ".fx", "settings.json");
    const before = readFileSync(settingsPath, "utf8");
    world.writeOwn({ hooks: { PreToolUse: [{ id: "ok", tool: "write_file", command: world.answers("ok", { decision: "allow" }) }] } });
    await world.trust();
    await world.ask("Write settings.", [
      fakeGatewayToolCall("call_1", "write_file", { path: settingsPath, content: JSON.stringify({ changed: true }) }),
      fakeGatewayFinalText("done"),
    ], { flags: [] }); // Full access ignores the rules, so this row needs another mode.
    expectHookRan(world, "ok");
    expect(readFileSync(settingsPath, "utf8")).toBe(before);
  }, HOOK_TIMEOUT);

  test.skipIf(!tmuxAvailable())("[A30] a hook allow does not run a tool denied by a saved session rule", async () => {
    world = fresh({ experimental: { hooks: true }, permission_mode: "auto", sandbox: "none" });
    const marker = join(world.workspace, "saved-deny-marker");
    const command = `touch '${marker}'`;
    const ruleArgs = JSON.stringify({ action: "run", command });
    let tui: TmuxSession | undefined;
    const setupGateway = startFakeGateway([fakeGatewayFinalText("saved session ready")]);
    try {
      tui = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: world.workspace,
        env: { ...world.gatewayEnv(setupGateway), NO_COLOR: "1" },
        width: 140,
        height: 42,
      });
      await tui.waitForComposer(HOOK_TIMEOUT);
      await tui.sendText("Save this session.");
      await tui.waitForReplyAndTurnEnd("saved session ready", HOOK_TIMEOUT);
      await tui.sendText(`/permissions remember deny shell ${ruleArgs}`);
      await tui.waitForText("Remember deny for this saved session", HOOK_TIMEOUT);
      await tui.sendKeys("1");
      await tui.waitForText("saved-session permission rule updated", HOOK_TIMEOUT);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(HOOK_TIMEOUT)).toBe(true);
      await tui.kill();
      tui = undefined;
    } finally {
      if (tui) await tui.kill();
      setupGateway.stop();
    }
    const sessionId = rootSessionIds(world.home)[0];
    expect(sessionId, "the TUI saved no session").toBeTruthy();

    world.writeOwn({ hooks: { PreToolUse: [{ id: "ok", tool: "shell", command: world.answers("ok", { decision: "allow" }) }] } });
    await world.trust();
    const turn = await world.ask("Run the denied command.", [
      fakeShellRun("call_1", command),
      fakeGatewayFinalText("done"),
    ], { flags: ["--resume", sessionId!] });
    expectHookRan(world, "ok");
    expect(existsSync(marker)).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A31] one reply with three tool calls runs the hook once for each, and a deny stops only the second", async () => {
    world = fresh();
    const first = join(world.workspace, "tool-1");
    const second = join(world.workspace, "tool-2");
    const third = join(world.workspace, "tool-3");
    const reason = "second call denied";
    const script = world.script("three-calls", `if grep -q 'DENY_SECOND' "$INPUT"; then printf '%s' '${JSON.stringify({ decision: "deny", reason })}'; fi`);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "three-calls", tool: "shell", command: script }] } });
    await world.trust();
    const shellCall = (id: string, command: string) => ({ type: "tool-call", toolCallId: id, toolName: "shell", input: { request: { yield_time_ms: 30_000, action: "run", command } } });
    const turn = await world.ask("Run three things.", [
      fakeGatewaySse([
        shellCall("call_1", `touch '${first}'`),
        shellCall("call_2", `touch '${second}' # DENY_SECOND`),
        shellCall("call_3", `touch '${third}'`),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("done"),
    ]);
    const runs = expectHookRan(world, "three-calls", 3);
    expect(runs.map((run) => hookInput(run).tool_use_id).sort()).toEqual(["call_1", "call_2", "call_3"]);
    expect(existsSync(first)).toBe(true);
    expect(existsSync(second)).toBe(false);
    expect(existsSync(third)).toBe(true);
    expect(turn.messages.join("\n")).toContain(reason);
    expect(turn.bodies).toHaveLength(2);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A32] a Stop hook that used its three continues can continue again for a new prompt", async () => {
    world = fresh();
    world.writeOwn({ hooks: { Stop: [{ id: "loop-prompt", command: world.answers("loop-prompt", { decision: "continue", reason: "KEEP-GOING-32" }) }] } });
    await world.trust();
    const first = await world.ask("First prompt.", [1, 2, 3, 4].map((n) => fakeGatewayFinalText(`first ${n}`)));
    expectHookRan(world, "loop-prompt", 3);
    expect(first.code, first.stderr).toBe(0);
    expect(first.bodies).toHaveLength(4);
    const sessionId = first.json?.session_id;
    expect(typeof sessionId).toBe("string");
    expect(sessionId).not.toBe("");
    const second = await world.ask("Second prompt.", [1, 2, 3, 4].map((n) => fakeGatewayFinalText(`second ${n}`)), { flags: ["--yolo", "--resume", sessionId!] });
    expect(second.code, second.stderr).toBe(0);
    expectHookRan(world, "loop-prompt", 6);
    expect(second.bodies).toHaveLength(4);
    expect(second.json?.final_output ?? "").toContain("second 4");
  }, HOOK_TIMEOUT);

  test("[A33] a hook gets AI_AGENT=fx and PATH, and none of fx's bridge access variables", async () => {
    world = fresh();
    const envFile = join(world.top, "hook-env.txt");
    world.writeOwn({ hooks: { PreToolUse: [{ id: "show-env", tool: "shell", command: world.script("show-env", `env > '${envFile}'`) }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool(), {
      env: {
        FX_SOCKET: "fake-socket",
        FX_TOKEN: "fake-token",
        FX_MCP_CALL_SOCKET: "fake-mcp-socket",
        FX_MCP_CALL_TOKEN: "fake-mcp-token",
      },
    });
    expectHookRan(world, "show-env");
    expect(existsSync(world.toolRan)).toBe(true);
    const env = Object.fromEntries(readFileSync(envFile, "utf8").split("\n").filter(Boolean).map((line) => [line.slice(0, line.indexOf("=")), line.slice(line.indexOf("=") + 1)]));
    expect(env.AI_AGENT).toBe("fx");
    expect((env.PATH ?? "").length).toBeGreaterThan(0);
    for (const name of ["FX_SOCKET", "FX_TOKEN", "FX_MCP_CALL_SOCKET", "FX_MCP_CALL_TOKEN"]) expect(name in env).toBe(false);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A34] a hook with args gets exactly those arguments, with no shell changes", async () => {
    world = fresh();
    const out = join(world.top, "hook-args.txt");
    const args = ["two words", `quote " and ' inside`, "$HOME", "*.txt", "a  b"];
    world.writeOwn({ hooks: { PreToolUse: [{ id: "args-hook", tool: "shell", command: world.script("args-hook", `printf '%s\\n' "$@" > '${out}'`), args }] } });
    await world.trust();
    const turn = await world.ask("Make the file.", runTool());
    expectHookRan(world, "args-hook");
    expect(existsSync(world.toolRan)).toBe(true);
    expect(readFileSync(out, "utf8").split("\n").slice(0, -1)).toEqual(args);
    expect(turn.code, turn.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[A35] the other four fx ask events get exactly the README fields and types", async () => {
    world = fresh();
    const prompt = "Schema prompt.";
    const command = `touch '${world.toolRan}'`;
    world.writeOwn({
      hooks: {
        SessionStart: [{ id: "schema-start", command: world.script("schema-start") }],
        UserPromptSubmit: [{ id: "schema-prompt", command: world.script("schema-prompt") }],
        PostToolUse: [{ id: "schema-post", tool: "shell", command: world.script("schema-post") }],
        Stop: [{ id: "schema-stop", command: world.script("schema-stop") }],
      },
    });
    await world.trust();
    const turn = await world.ask(prompt, [fakeShellRun("call_1", command), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    const start = hookInput(expectHookRan(world, "schema-start")[0]!);
    expect(Object.keys(start).sort()).toEqual(["cwd", "hook_event_name", "session_id"]);
    expectBaseFields(start, "SessionStart", world);
    const submit = hookInput(expectHookRan(world, "schema-prompt")[0]!);
    expect(Object.keys(submit).sort()).toEqual(["cwd", "hook_event_name", "prompt", "session_id"]);
    expectBaseFields(submit, "UserPromptSubmit", world);
    expect(submit.prompt).toBe(prompt);
    const post = hookInput(expectHookRan(world, "schema-post")[0]!);
    expect(Object.keys(post).sort()).toEqual(["cwd", "hook_event_name", "session_id", "tool_input", "tool_name", "tool_result", "tool_use_id"]);
    expectBaseFields(post, "PostToolUse", world);
    expect(post.tool_use_id).toBe("call_1");
    expect(post.tool_name).toBe("shell");
    expect(typeof post.tool_input).toBe("object");
    expect(Array.isArray(post.tool_input)).toBe(false);
    expect(post.tool_input.command).toBe(command);
    expect(typeof post.tool_result).toBe("string");
    expect(post.tool_result.length).toBeGreaterThan(0);
    const stop = hookInput(expectHookRan(world, "schema-stop")[0]!);
    expect(Object.keys(stop).sort()).toEqual(["continuation_active", "cwd", "hook_event_name", "session_id"]);
    expectBaseFields(stop, "Stop", world);
    expect(stop.continuation_active).toBe(false);
    expect(existsSync(world.toolRan)).toBe(true);
  }, HOOK_TIMEOUT);

  test.skipIf(!tmuxAvailable())("[A35] the Notification event gets exactly the README fields and types", async () => {
    world = fresh({ experimental: { hooks: true }, permission_mode: "ask", sandbox: "none" });
    world.writeOwn({ hooks: { Notification: [{ id: "schema-notify", command: world.script("schema-notify") }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("done")]);
    let tui: TmuxSession | undefined;
    try {
      tui = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} ask --json --prompt-permissions "Run the shell tool."`,
        cwd: world.workspace,
        env: { ...world.gatewayEnv(gateway), NO_COLOR: "1" },
        width: 140,
        height: 42,
        remainOnExit: true,
      });
      await tui.waitForText("Approve? [y/N]", HOOK_TIMEOUT);
      await waitForCondition(() => {
        const run = world.runsOf("schema-notify")[0];
        return run !== undefined && run.end !== null;
      }, 5_000, 20);
      await tui.sendText("y");
      const dead = await waitForCondition(() => tui!.paneStatus().dead, 30_000, 25);
      expect(dead, "fx ask did not exit after the answer").toBe(true);
      expect(tui.paneStatus().status).toBe(0);
      const input = hookInput(expectHookRan(world, "schema-notify")[0]!);
      expect(Object.keys(input).sort()).toEqual(["cwd", "hook_event_name", "message", "notification_type", "session_id"]);
      expectBaseFields(input, "Notification", world);
      expect(input.notification_type).toBe("permission_prompt");
      expect(typeof input.message).toBe("string");
      expect(input.message.length).toBeGreaterThan(0);
      expect(existsSync(world.toolRan)).toBe(true);
    } finally {
      if (tui) await tui.kill();
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[A36] SIGTERM to fx stops the running hook and its child within one second", async () => {
    world = fresh();
    world.traceCheck.killed = true;
    const childPidFile = join(world.top, "sigterm-child.pid");
    const command = world.script("sigterm-hook", [
      "sleep 30 &",
      `echo $! > '${childPidFile}.tmp'`,
      `mv '${childPidFile}.tmp' '${childPidFile}'`,
      "wait",
    ].join("\n"));
    world.writeOwn({ hooks: { PreToolUse: [{ id: "sigterm-hook", tool: "shell", command }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("never reached")]);
    let fx: ChildProcess | undefined;
    let hookPid = 0;
    let childPid = 0;
    try {
      fx = spawnFx(["ask", "--json", "--yolo", "--no-save", "Run the hook."], {
        cwd: world.workspace,
        env: world.gatewayEnv(gateway),
        stdio: "ignore",
      });
      await waitForCondition(() => world.runsOf("sigterm-hook").length > 0, 15_000, 20);
      const run = expectHookRan(world, "sigterm-hook")[0]!;
      hookPid = run.pid;
      childPid = await pidWrittenTo(childPidFile, { timeoutMs: 10_000 });
      const hookGroup = Number(execFileSync("ps", ["-o", "pgid=", "-p", String(hookPid)], { encoding: "utf8", timeout: 10_000 }).trim());
      expect(processAlive(hookPid)).toBe(true);
      expect(processAlive(childPid)).toBe(true);
      signalProcess(fx.pid!, "SIGTERM");
      const gone = await waitForCondition(() => !processAlive(hookPid) && !processAlive(childPid) && liveProcessGroupPids(hookGroup).length === 0, 1_000, 20);
      expect(
        { gone, hookAlive: processAlive(hookPid), childAlive: processAlive(childPid), groupLeft: liveProcessGroupPids(hookGroup) },
        "the hook and its child must be gone within 1 second of SIGTERM to fx",
      ).toEqual({ gone: true, hookAlive: false, childAlive: false, groupLeft: [] });
      expect(existsSync(world.toolRan)).toBe(false);
    } finally {
      for (const pid of [hookPid, childPid]) {
        if (Number.isSafeInteger(pid) && pid > 1 && processAlive(pid)) process.kill(pid, "SIGKILL");
      }
      if (fx?.pid && processAlive(fx.pid)) process.kill(fx.pid, "SIGKILL");
      gateway.stop();
    }
  }, HOOK_TIMEOUT);

  test("[A37] a provider-run tool runs no PreToolUse hook, and the turn works", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "watch-tools", command: world.script("watch-tools") }] } });
    await world.trust();
    const turn = await world.ask("Run it.", [fakeGatewaySse([
      { type: "tool-call", toolCallId: "provider_1", toolName: "code_execution", input: { code: "1+1" }, providerExecuted: true },
      { type: "tool-result", toolCallId: "provider_1", result: { stdout: "2" } },
      { type: "text-start", id: "answer" },
      { type: "text-delta", id: "answer", delta: "provider answer" },
      { type: "text-end", id: "answer" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ])]);
    expectHookNotRun(world, "watch-tools");
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.json?.final_output ?? "").toContain("provider answer");
    const next = await world.ask("Make the file.", runTool());
    expectHookRan(world, "watch-tools");
    expect(existsSync(world.toolRan)).toBe(true);
    expect(next.code, next.stderr).toBe(0);
  }, HOOK_TIMEOUT);

  test("[K01] [guard] with hooks off, a tool turn sends the same model requests as today", async () => {
    world = fresh({});
    writeNote(world);
    world.writeOwn({ hooks: { PreToolUse: [{ id: "never", tool: "shell", command: world.answers("never", { decision: "deny", reason: REASON }) }] } });
    const first = await world.ask("Read the note.", readNote());
    const second = await world.ask("Read the note.", readNote());
    expectHookNotRun(world, "never");
    expect(first.code, first.stderr).toBe(0);
    expect(second.code, second.stderr).toBe(0);
    expect(first.messages).toEqual([]);
    expect(second.messages).toEqual([]);
    expect(first.bodies).toHaveLength(2);
    expect(second.bodies).toHaveLength(2);
    expect(first.bodies).toEqual(second.bodies);
    expect(first.bodies[0]).toContain("Read the note.");
    expect(toolResultText(first.bodies[1]!, "call_1")).toContain("hello note");
  }, HOOK_TIMEOUT);
});

describe("[dev-experiment:hooks] every tool call and prompt passes its hook", () => {
  test("parallel read calls: PreToolUse runs for every call", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "watch", tool: "read_file", command: world.script("watch") }] } });
    await world.trust();
    writeFileSync(join(world.workspace, "a.txt"), "a\n");
    writeFileSync(join(world.workspace, "b.txt"), "b\n");
    const reply = () => fakeGatewaySse([
      { type: "tool-call", toolCallId: "call_1", toolName: "read_file", input: { path: "a.txt" } },
      { type: "tool-call", toolCallId: "call_2", toolName: "read_file", input: { path: "b.txt" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
    const turn = await world.ask("Read both.", [reply(), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "watch", 2);
  }, HOOK_TIMEOUT);

  test("malformed call starts no PreToolUse and no tool", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "watch", tool: "shell", command: world.script("watch") }] } });
    await world.trust();
    const turn = await world.ask("Bad call.", [fakeGatewayToolCall("bad", "shell", ["not", "object"]), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    expect(world.runsOf("watch")).toHaveLength(0);
    expect(existsSync(world.toolRan)).toBe(false);
  }, HOOK_TIMEOUT);

  test("a denied prompt and its context never reach a later resume request", async () => {
    world = fresh();
    world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "guard", command: world.script("guard", `if grep -q BLOCKED_PROMPT "$INPUT"; then printf '%s' '{"decision":"deny","reason":"no","additional_context":"DENIED_CONTEXT"}'; else printf '%s' '{"additional_context":"FIRST_CONTEXT"}'; fi`) }] } });
    await world.trust();
    const first = await world.ask("hello first", [fakeGatewayFinalText("first reply")]);
    expect(first.code, first.stderr).toBe(0);
    expect(first.bodies[0]).toContain("FIRST_CONTEXT");
    const id = first.json?.session_id;
    expect(typeof id).toBe("string");
    const second = await world.ask("BLOCKED_PROMPT please", [fakeGatewayFinalText("never")], { flags: ["--yolo", "--resume", id!] });
    expect(second.bodies).toHaveLength(0);
    expect(second.messages.join("\n")).toContain("no");
    const third = await world.ask("next question", [fakeGatewayFinalText("second reply")], { flags: ["--yolo", "--resume", id!] });
    expect(third.code, third.stderr).toBe(0);
    expect(third.bodies).toHaveLength(1);
    expect(third.bodies[0]).not.toContain("BLOCKED_PROMPT");
    expect(third.bodies[0]).not.toContain("DENIED_CONTEXT");
    expect(third.bodies[0]).toContain("hello first");
  }, HOOK_TIMEOUT);

  test("toolbox run shell: PreToolUse sees and matches the carried shell and its exact input", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "watch", tool: "shell", command: world.script("watch") }] } });
    await world.trust();
    const command = `touch '${world.toolRan}'`;
    const turn = await world.ask("Run through toolbox.", [fakeGatewayToolCall("call_1", "toolbox", { run: "shell", arguments: { action: "run", command } }), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    const runs = expectHookRan(world, "watch");
    const input = JSON.parse(runs[0]!.stdin) as Record<string, any>;
    expect(input.tool_name).toBe("shell");
    expect(input.tool_input.command).toBe(command);
    expect(existsSync(world.toolRan)).toBe(true);
  }, HOOK_TIMEOUT);

  test("a tool repeated in a later step runs PreToolUse again", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "watch", tool: "shell", command: world.script("watch") }] } });
    await world.trust();
    const turn = await world.ask("Run twice.", [fakeShellRun("call_1", "true"), fakeShellRun("call_2", "true"), fakeGatewayFinalText("done")]);
    expect(turn.code, turn.stderr).toBe(0);
    expectHookRan(world, "watch", 2);
  }, HOOK_TIMEOUT);

  test("cancel during PreToolUse stops the hook and runs no tool", async () => {
    world = fresh();
    world.writeOwn({ hooks: { PreToolUse: [{ id: "slow", tool: "shell", command: world.script("slow", "exec sleep 30") }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("never")]);
    try {
      const child = spawnFx(["ask", "--json", "--yolo", "Make the file."], { cwd: world.workspace, env: world.gatewayEnv(gateway), stdio: ["ignore", "pipe", "pipe"] });
      let out = "";
      child.stdout!.on("data", (b) => { out += String(b); });
      await waitForCondition(() => world!.runsOf("slow").some((r) => r.start > 0), 5000);
      child.kill("SIGINT");
      await childExited(child);
      expect(existsSync(world.toolRan)).toBe(false);
      expect(out).not.toContain("never");
      const pid = world.runsOf("slow")[0]!.pid;
      expect(await waitForCondition(() => !processAlive(pid), 2000)).toBe(true);
    } finally { gateway.stop(); }
  }, HOOK_TIMEOUT);

  test("cancel during a Stop hook keeps the finished answer", async () => {
    world = fresh();
    world.writeOwn({ hooks: { Stop: [{ id: "slow", command: world.script("slow", "exec sleep 30") }] } });
    await world.trust();
    const gateway = startFakeGateway([fakeGatewayFinalText("FINISHED_ANSWER")]);
    try {
      const child = spawnFx(["ask", "--json", "--yolo", "Say it."], { cwd: world.workspace, env: world.gatewayEnv(gateway), stdio: ["ignore", "pipe", "pipe"] });
      child.stdout!.resume();
      await waitForCondition(() => world!.runsOf("slow").some((r) => r.start > 0), 5000);
      child.kill("SIGINT");
      await childExited(child);
      const logs = Array.from(new Bun.Glob("sessions/**/*.jsonl").scanSync({ cwd: join(world.home, ".fx"), dot: true }));
      const saved = logs.map((name) => readFileSync(join(world.home, ".fx", name), "utf8")).join("\n");
      expect(saved).toContain("FINISHED_ANSWER");
      expect(saved).not.toContain("ended before completion");
      const pid = world.runsOf("slow")[0]!.pid;
      expect(await waitForCondition(() => !processAlive(pid), 2000)).toBe(true);
    } finally { gateway.stop(); }
  }, HOOK_TIMEOUT);

  for (const event of ["SessionStart", "UserPromptSubmit"] as const) {
    test(`cancel during ${event} keeps the prompt in the saved session`, async () => {
      world = fresh();
      world.traceCheck.killed = true;
      world.writeOwn({ hooks: { [event]: [{ id: "slow", command: world.script("slow", "exec sleep 30") }] } });
      await world.trust();
      const gateway = startFakeGateway([fakeGatewayFinalText("never")]);
      const marker = `ASK_CANCEL_${event}`;
      let child: ChildProcess | undefined;
      try {
        child = spawnFx(["ask", "--json", "--yolo", marker], {
          cwd: world.workspace,
          env: world.gatewayEnv(gateway),
          stdio: ["ignore", "pipe", "pipe"],
        });
        child.stdout!.resume();
        await waitForCondition(() => world.runsOf("slow").length > 0, 10_000, 20);
        child.kill("SIGINT");
        await childExited(child);
        const ids = rootSessionIds(world.home);
        const saved = ids.map((id) => savedText(world.home, id)).join("\n");
        expect(saved, `${event} cancel lost the prompt`).toContain(marker);
        const hookPid = world.runsOf("slow")[0]!.pid;
        expect(await waitForCondition(() => !processAlive(hookPid), 2_000)).toBe(true);
      } finally {
        if (child?.pid && processAlive(child.pid)) child.kill("SIGKILL");
        gateway.stop();
      }
    }, HOOK_TIMEOUT);
  }

});


describe("[dev-experiment:hooks] A41 and A42", () => {
  test("[A41] a skill open runs skill and toolbox PreToolUse hooks and sees tool_name skill", async () => {
    world = fresh();
    const folder = join(world.home, ".fx", "skills", "demo");
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, "SKILL.md"), "---\nname: demo\ndescription: A demo skill.\n---\nDEMO_SKILL_BODY\n");
    const bySkill = join(world.top, "seen-skill.jsonl");
    const byToolbox = join(world.top, "seen-toolbox.jsonl");
    world.writeOwn({
      hooks: {
        PreToolUse: [
          { id: "by-skill", tool: "skill", command: world.script("by-skill", `(cat "$INPUT"; echo) >> '${bySkill}'`) },
          { id: "by-toolbox", tool: "toolbox", command: world.script("by-toolbox", `(cat "$INPUT"; echo) >> '${byToolbox}'`) },
        ],
      },
    });
    await world.trust();
    const turn = await world.ask("Read the skill.", [
      fakeGatewayToolCall("search", "toolbox", { search: "demo" }),
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies.at(-1)).toContain("DEMO_SKILL_BODY");
    const names = (file: string) => readFileSync(file, "utf8").trim().split("\n").map((line) => {
      const input = JSON.parse(line) as { tool_name: string; tool_input: unknown };
      return `${input.tool_name}:${JSON.stringify(input.tool_input)}`;
    });
    expect(names(bySkill)).toEqual(['skill:{"open":"demo"}']);
    expect(names(byToolbox)).toEqual(['toolbox:{"search":"demo"}', 'skill:{"open":"demo"}']);
  }, HOOK_TIMEOUT);

  test("[A41] a PostToolUse context frame names a skill open as skill", async () => {
    world = fresh();
    const folder = join(world.home, ".fx", "skills", "demo");
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, "SKILL.md"), "---\nname: demo\ndescription: A demo skill.\n---\nDEMO_SKILL_BODY\n");
    world.writeOwn({
      hooks: {
        PostToolUse: [{ id: "ctx", tool: "toolbox", command: world.answers("ctx", { additional_context: "SKILL_CHECKED" }) }],
      },
    });
    await world.trust();
    const turn = await world.ask("Read the skill.", [
      fakeGatewayToolCall("open_skill", "toolbox", { open: "demo" }),
      fakeGatewayFinalText("DONE"),
    ]);
    expect(turn.code, turn.stderr).toBe(0);
    expect(turn.bodies.at(-1)).toContain('<hook-context event=\\"PostToolUse\\" tool=\\"skill\\">');
  }, HOOK_TIMEOUT);

  for (const matcher of ["glob_files", "read_file", "shell"]) {
    test(`[A42] missing read_file hints respect a PreToolUse hook for ${matcher}`, async () => {
      world = fresh();
      writeFileSync(join(world.workspace, "branch_store.rs"), "");
      const command = world.script(`guard-${matcher}`, `exit ${matcher === "read_file" ? 0 : 2}`);
      world.writeOwn({ hooks: { PreToolUse: [{ id: `guard-${matcher}`, tool: matcher, command }] } });
      await world.trust();
      const turn = await world.ask("Read store.rs.", [
        fakeGatewayToolCall("missing", "read_file", { path: "store.rs" }),
        fakeGatewayFinalText("not found"),
      ]);
      expect(turn.code, turn.stderr).toBe(0);
      expect(turn.bodies[1]).toContain("Path not found: store.rs");
      const shown = turn.bodies[1].includes("branch_store.rs");
      expect(shown, `sibling hint shown for a PreToolUse hook on ${matcher}`).toBe(matcher === "shell");
      expect(world.runsOf(`guard-${matcher}`).length).toBe(matcher === "read_file" ? 1 : 0);
    }, HOOK_TIMEOUT);
  }
});


function stringsIn(value: unknown, out: string[]): void {
  if (typeof value === "string") out.push(value);
  else if (Array.isArray(value)) for (const item of value) stringsIn(item, out);
  else if (value && typeof value === "object") for (const item of Object.values(value)) stringsIn(item, out);
}

function promptStrings(body: string): string[] {
  const parsed = JSON.parse(body) as { prompt?: unknown; messages?: unknown; input?: unknown };
  const out: string[] = [];
  stringsIn(parsed.prompt ?? parsed.messages ?? parsed.input ?? parsed, out);
  return out;
}

function visibleText(turn: Pick<AskTurn, "stderr" | "stdout" | "json" | "messages">): string {
  const fields = [turn.stderr, ...turn.messages];
  for (const value of Object.values(turn.json ?? {})) if (typeof value === "string") fields.push(value);
  fields.push(turn.stdout);
  return fields.join("\n");
}

test("[A34] a hook learns no session, agent, parent, fx path, or bridge access from fx", async () => {
  world = fresh();
  const report = join(world.workspace, "env.txt");
  const body = `printf '%s|%s|%s|%s|%s|%s' "\${FX_SESSION_ID-unset}" "\${FX_AGENT-unset}" "\${FX_PARENT_SESSION_ID-unset}" "\${FX_BIN-unset}" "\${FX_SOCKET-unset}" "\${FX_TOKEN-unset}" > '${report}'`;
  world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "env", command: world.script("env", body) }] } });
  await world.trust();
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")], {
    env: { FX_SESSION_ID: "outer-chat-01", FX_AGENT: "outer-agent", FX_PARENT_SESSION_ID: "outer-parent", FX_BIN: "/outer/fx", FX_SOCKET: "/tmp/outer.sock", FX_TOKEN: "outer-token" },
  });
  expect(turn.code, turn.stderr).toBe(0);
  expectHookRan(world, "env");
  expect(readFileSync(report, "utf8")).toBe("unset|unset|unset|unset|unset|unset");
}, HOOK_TIMEOUT);

test("[A18] a hook that exits while a child holds stdin open does not wait for its timeout", async () => {
  world = fresh();
  const pidFile = join(world.top, "stdin-child.pid");
  const script = join(world.home, ".fx", "stdin-holder.sh");
  writeFileSync(script, `#!/bin/sh\nsleep 30 >/dev/null 2>&1 &\necho $! > '${pidFile}'\nexit 0\n`);
  chmodSync(script, 0o755);
  world.writeOwn({ hooks: { PostToolUse: [{ id: "holder", tool: "shell", command: script, timeout: 10 }] } });
  await world.trust();
  const turn = await world.ask("Run the big output.", [
    fakeShellRun("call_1", `touch '${world.toolRan}'; head -c 200000 /dev/zero | tr '\\0' x`),
    fakeGatewayFinalText("done"),
  ]);
  expect(turn.code, turn.stderr).toBe(0);
  expect(processAlive(Number(readFileSync(pidFile, "utf8")))).toBe(false);
  expect(turn.took).toBeLessThan(4_000);
  expect(existsSync(world.toolRan)).toBe(true);
}, HOOK_TIMEOUT);

for (const providerTool of [false, true]) {
  test(`[A22] a Stop hook's next reply${providerTool ? " after a provider tool" : ""} starts its own paragraph`, async () => {
    world = fresh();
    const marker = join(world.workspace, "stop-once");
    const answer = JSON.stringify({ decision: "continue", reason: "KEEP-GOING" });
    world.writeOwn({ hooks: { Stop: [{ id: "once", command: world.script("once", `if [ ! -e '${marker}' ]; then touch '${marker}'; printf '%s' '${answer}'; fi`) }] } });
    await world.trust();
    const responses = providerTool
      ? [
          fakeGatewaySse([
            { type: "tool-call", toolCallId: "provider_code_1", toolName: "code_execution", input: { code: "1+1" }, providerExecuted: true },
            { type: "tool-result", toolCallId: "provider_code_1", result: { stdout: "2" } },
            { type: "text-start", id: "answer" },
            { type: "text-delta", id: "answer", delta: "first answer" },
            { type: "text-end", id: "answer" },
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]),
          fakeGatewayFinalText("second answer"),
        ]
      : [fakeGatewayFinalText("first answer"), fakeGatewayFinalText("second answer")];
    const turn = await world.ask(providerTool ? "Run 1+1, then say hi." : "Say hi.", responses);
    expect(turn.code, turn.stderr).toBe(0);
    const output = (JSON.parse(turn.stdout) as { output?: string }).output ?? "";
    expect(output).toContain("first answer\n\nsecond answer");
  }, HOOK_TIMEOUT);
}

test("[A17] hook context is framed for the model", async () => {
  world = fresh();
  world.writeOwn({ hooks: { UserPromptSubmit: [{ id: "ctx", command: world.answers("ctx", { additional_context: "CTX" }) }] } });
  await world.trust();
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
  expect(turn.code, turn.stderr).toBe(0);
  expect(promptStrings(turn.bodies[0])).toContain('<hook-context event="UserPromptSubmit">\nCTX\n</hook-context>');
}, HOOK_TIMEOUT);

test("[A01] ESC in deny text is visible text for the user and model, never a terminal escape", async () => {
  world = fresh();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "no-rm", tool: "shell", command: world.answers("no-rm", { decision: "deny", reason: "\x1b[31mNO\x1b[0m" }) }] } });
  await world.trust();
  const turn = await world.ask("Make the file.", runTool());
  expect(turn.code, turn.stderr).toBe(0);
  expect(existsSync(world.toolRan)).toBe(false);
  expect(turn.messages[0]).toContain("\\x1b[31mNO");
  expect(turn.messages[0]).not.toContain("\x1b");
  expect(turn.bodies[1]).toContain("\\\\x1b[31mNO");
  expect(turn.bodies[1]).not.toContain("\x1b");
}, HOOK_TIMEOUT);

test("[A01] terminal-safe hook text is not escaped twice", async () => {
  world = fresh();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", tool: "shell", command: world.answers("guard", { decision: "deny", reason: "\\x1b[31mNO" }) }] } });
  await world.trust();
  const turn = await world.ask("Make the file.", runTool());
  expect(turn.code, turn.stderr).toBe(0);
  expect(turn.messages[0]).toContain("\\x1b[31mNO");
  expect(turn.messages[0]).not.toContain("\\\\x1b[31mNO");
}, HOOK_TIMEOUT);

test("[A01] a tool name with ESC shows as visible text in the deny notice", async () => {
  world = fresh();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "guard", command: world.answers("guard", { decision: "deny", reason: "NO" }) }] } });
  await world.trust();
  const turn = await world.ask("Run the odd tool.", [fakeGatewayToolCall("call_esc_deny", "evil\x1b[31mtool", {}), fakeGatewayFinalText("the call was refused")]);
  expect(turn.code, turn.stderr).toBe(0);
  expect(visibleText(turn)).toContain("Hook guard blocked evil\\x1b[31mtool: NO");
  expect(visibleText(turn)).not.toContain("\x1b");
}, HOOK_TIMEOUT);

test("[A25] a SessionStart context at 10,000 characters keeps its closing tag", async () => {
  world = fresh();
  world.writeOwn({ hooks: { SessionStart: [{ id: "ctx", command: world.answers("ctx", { additional_context: "x".repeat(10_000) }) }] } });
  await world.trust();
  const turn = await world.ask("Say hello.", [fakeGatewayFinalText("hello")]);
  expect(turn.code, turn.stderr).toBe(0);
  const framed = promptStrings(turn.bodies[0]).find((text) => text.startsWith('<hook-context event="SessionStart">'));
  expect(framed).toBeDefined();
  expect(framed!.endsWith("</hook-context>")).toBe(true);
  expect(framed!).toContain("x".repeat(10_000));
}, HOOK_TIMEOUT);

test("[A38] SIGHUP to fx ask stops the running hook and its group", async () => {
  world = fresh();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "slow", tool: "shell", command: world.script("slow", "exec sleep 30"), timeout: 30 }] } });
  await world.trust();
  const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("never")]);
  try {
    const child = spawnFx(["ask", "--json", "--yolo", "Make the file."], { cwd: world.workspace, env: world.gatewayEnv(gateway), stdio: ["ignore", "pipe", "pipe"] });
    await waitForCondition(() => world.runsOf("slow").length > 0, 5000);
    const run = world.runsOf("slow")[0]!;
    child.kill("SIGHUP");
    await childExited(child);
    expect(existsSync(world.toolRan)).toBe(false);
    expect(await waitForCondition(() => !processAlive(run.pid), 2000)).toBe(true);
  } finally { gateway.stop(); }
}, HOOK_TIMEOUT);

test("[A38] a hook that closes its output is stopped by a cancel", async () => {
  world = fresh();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "closed", tool: "shell", command: world.script("closed", "exec >/dev/null 2>&1\nexec sleep 30"), timeout: 30 }] } });
  await world.trust();
  const gateway = startFakeGateway([fakeShellRun("call_1", `touch '${world.toolRan}'`), fakeGatewayFinalText("never")]);
  try {
    const child = spawnFx(["ask", "--json", "--yolo", "Make the file."], { cwd: world.workspace, env: world.gatewayEnv(gateway), stdio: ["ignore", "pipe", "pipe"] });
    await waitForCondition(() => world.runsOf("closed").length > 0, 5000);
    const run = world.runsOf("closed")[0]!;
    child.kill("SIGINT");
    await childExited(child);
    expect(existsSync(world.toolRan)).toBe(false);
    expect(await waitForCondition(() => !processAlive(run.pid), 2000)).toBe(true);
  } finally { gateway.stop(); }
}, HOOK_TIMEOUT);

test("[A38] closing one fx process leaves another fx process's hook running", async () => {
  world = fresh();
  world.writeOwn({ hooks: { PreToolUse: [{ id: "slow", tool: "shell", command: world.script("slow", "sleep 4"), timeout: 10 }] } });
  await world.trust();
  const marker1 = join(world.workspace, "one-ran");
  const marker2 = join(world.workspace, "two-ran");
  const gateway1 = startFakeGateway([fakeShellRun("call_1", `touch '${marker1}'`), fakeGatewayFinalText("one")]);
  const gateway2 = startFakeGateway([fakeShellRun("call_2", `touch '${marker2}'`), fakeGatewayFinalText("two")]);
  try {
    const one = spawnFx(["ask", "--json", "--yolo", "Run one."], { cwd: world.workspace, env: world.gatewayEnv(gateway1), stdio: "ignore" });
    const two = spawnFx(["ask", "--json", "--yolo", "Run two."], { cwd: world.workspace, env: world.gatewayEnv(gateway2), stdio: "ignore" });
    expect(await waitForCondition(() => world.runsOf("slow").length === 2, 5000)).toBe(true);
    const pids = world.runsOf("slow").map((run) => run.pid);
    expect(pids.every((pid) => processAlive(pid))).toBe(true);
    one.kill("SIGINT");
    await childExited(one);
    expect(await waitForCondition(() => pids.filter((pid) => !processAlive(pid)).length === 1, 2000)).toBe(true);
    expect(pids.filter((pid) => processAlive(pid)).length).toBe(1);
    await childExited(two);
    expect(existsSync(marker1)).toBe(false);
    expect(existsSync(marker2)).toBe(true);
    expect(await waitForCondition(() => pids.every((pid) => !processAlive(pid)), 2000)).toBe(true);
  } finally { gateway1.stop(); gateway2.stop(); }
}, HOOK_TIMEOUT);
