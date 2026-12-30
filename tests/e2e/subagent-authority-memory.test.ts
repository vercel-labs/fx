// A subagent's 60 tool calls in one turn with 1,000 MCP tools loaded must not
// grow the process by about 2.5 MB per call. The copies the live-authority
// check made lived in the turn arena until the turn ended. The memory is read
// from outside fx with `ps`, at two tool-call boundaries of the same turn.
import { afterEach, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { contentText } from "./conditional-guidance-oracle";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runTeardownSync } from "../evals/eval-helpers";
import { bunSpawnFx } from "./fx-spawn";
import { startManyMcpHttpServers, writeManyMcpConfig } from "./fixtures/mcp-many";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewayToolCall, startDynamicFakeGateway } from "./tmux-helpers";

const MODEL = FAKE_GATEWAY_MODEL;
const SERVER = "s0000";
const PARENT_MARKER = "MEM_PARENT_MARKER";
const CHILD_MARKER = "MEM_CHILD_MARKER";
const ALLOWED_CALLS = 60;
const EARLY_AFTER = 5;
// Over 55 calls, five base-commit runs of the root-turn control with the 1,000
// MCP tools loaded grew 1,976..2,000 KiB; five leaking child-turn runs grew
// 86,628..86,632 KiB. 16 MiB is 8x the flat control and 5x below the leak.
const MAX_GROWTH_KIB = 16 * 1024;
const ALLOWED_RESULT = "[glob] 1 matches for notes.txt\n - notes.txt\n";
const DENIED_RESULT = "Not executed";

function resultOf(body: string, id: string): string | null {
  const prompt = (JSON.parse(body) as { prompt: Array<{ content?: unknown }> }).prompt;
  const part = prompt
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === id);
  return part ? contentText(part.output) : null;
}

function rssKib(pid: number): number {
  return Number.parseInt(
    execFileSync("ps", ["-o", "rss=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }).trim(),
    10,
  );
}

let root: string | null = null;
let gateway: ReturnType<typeof startDynamicFakeGateway> | null = null;
let many: ReturnType<typeof startManyMcpHttpServers> | null = null;
let proc: ReturnType<typeof bunSpawnFx> | null = null;

afterEach(() => {
  runTeardownSync([
    ["stop fx", () => { if (proc && proc.exitCode === null) proc.kill(); }],
    ["stop gateway", () => gateway?.stop()],
    ["stop mcp", () => many?.stop()],
    ["remove home", () => { if (root) cleanupIsolatedTestHome(root); }],
  ]);
  proc = null;
  gateway = null;
  many = null;
  root = null;
});

test("a subagent's 60 tool calls keep flat memory with 1,000 MCP tools loaded, and allow and deny give today's results", async () => {
  root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "notes.txt"), "small note\n");
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission: { read_file: "deny" } }));
  many = startManyMcpHttpServers({ servers: 1, toolsPerServer: 1000, resultText: "MCP_TOOL_OK" });
  writeManyMcpConfig(join(home, ".fx", "mcp.json"), many, 1);

  const calls: Array<{ id: string; name: string; args: Record<string, unknown> }> = [
    { id: "mem_denied", name: "read_file", args: { path: "notes.txt" } },
    ...Array.from({ length: ALLOWED_CALLS }, (_, index) => ({
      id: `mem_allowed_${index + 1}`,
      name: "glob_files",
      args: { pattern: "notes.txt" },
    })),
  ];
  let fxPid: number | undefined;
  let childRequests = 0;
  let earlyKib: number | undefined;
  let lateKib: number | undefined;
  let warmupResult = "";
  let deniedResult: string | null = null;
  const allowedResults: Array<string | null> = [];
  let releaseParent: (response: Response) => void = () => {};
  const parentHeld = new Promise<Response>((resolve) => { releaseParent = resolve; });

  gateway = startDynamicFakeGateway(async (body) => {
    if (body.includes("Subagent report (untrusted agent output")) return fakeGatewayFinalText("PARENT_DONE");
    if (body.includes(CHILD_MARKER) && !body.includes(PARENT_MARKER)) {
      if (childRequests > 0) {
        const done = calls[childRequests - 1]!;
        const result = resultOf(body, done.id);
        if (done.id === "mem_denied") deniedResult = result;
        else allowedResults.push(result);
        const allowedDone = childRequests - 1;
        if (allowedDone === EARLY_AFTER) earlyKib = rssKib(fxPid!);
        if (allowedDone === ALLOWED_CALLS) lateKib = rssKib(fxPid!);
      }
      const next = calls[childRequests];
      childRequests += 1;
      if (next) return fakeGatewayToolCall(next.id, next.name, next.args);
      releaseParent(fakeGatewayFinalText("PARENT_DONE"));
      return fakeGatewayFinalText("CHILD_DONE");
    }
    if (body.includes('"toolCallId":"start_child"')) return parentHeld;
    if (resultOf(body, "warmup_toolbox") === null) {
      return fakeGatewayToolCall("warmup_toolbox", "toolbox", { search: "", server: SERVER, limit: 5 });
    }
    if (warmupResult === "") warmupResult = resultOf(body, "warmup_toolbox") ?? "";
    if (many && many.stats.toolsList === 0) {
      throw new Error(`the toolbox search did not load the MCP tool list: ${JSON.stringify(many.stats)}`);
    }
    return fakeGatewayToolCall("start_child", "subagent", {
      request: { action: "message", agent: "worker", message: `${CHILD_MARKER}\nRun the tool calls, then finish.` },
    });
  }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });

  proc = bunSpawnFx(["ask", "--json", "--full-access", `${PARENT_MARKER} Start the worker.`], {
    cwd: workspace,
    stdout: "pipe",
    stderr: "pipe",
    env: {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: home,
      TMPDIR: process.env.TMPDIR ?? "/tmp",
      AI_GATEWAY_API_KEY: "fake-authority-memory-key",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TRACE_LOG: join(home, "trace.log"),
      FX_TRACE_SCOPES: "tool,subagent",
      FX_MODEL: MODEL,
    },
  });
  fxPid = proc.pid;
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  const details = `exit=${code}\ntrace=${join(home, "trace.log")}\nstderr:\n${stderr.slice(-2000)}\nstdout:\n${stdout.slice(-1000)}`;

  expect(code, details).toBe(0);
  expect(many.stats.toolsList, `MCP tools/list count: ${many.stats.toolsList}`).toBeGreaterThan(0);
  expect(warmupResult).toContain("tool_00");
  expect(deniedResult, details).toBe(DENIED_RESULT);
  expect(allowedResults).toHaveLength(ALLOWED_CALLS);
  expect(allowedResults.every((result) => result === ALLOWED_RESULT), details).toBe(true);
  expect(earlyKib, details).toBeDefined();
  expect(lateKib, details).toBeDefined();
  const growthKib = lateKib! - earlyKib!;
  expect(
    growthKib,
    `RSS grew ${growthKib} KiB between call ${EARLY_AFTER} (${earlyKib} KiB) and call ${ALLOWED_CALLS} (${lateKib} KiB) ` +
      `over ${ALLOWED_CALLS - EARLY_AFTER} calls; limit ${MAX_GROWTH_KIB} KiB. ${details}`,
  ).toBeLessThan(MAX_GROWTH_KIB);
}, 180_000);
