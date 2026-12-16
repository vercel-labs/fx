// What each MCP path shows for a tool a deny rule names, by permission mode.
// One `fx ask` run per mode: a fake gateway scripts the model's calls (toolbox
// search, open of a small and of a large server, open and run of a tool, and
// a shell command's `fx mcp call` list, search, help and call), and each
// answer is read as shown or hidden. A subagent can run the same calls (its
// run saves the session, which subagents need).
// Shared by tests/e2e/mcp-stdio.test.ts and the TLA+ driver
// tests/tla/drivers/mcp_host/mcp-rules.test.ts.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runTeardownSync } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import { bunSpawnFx } from "./fx-spawn";
import { startManyMcpHttpServers } from "./fixtures/mcp-many";
import { fakeGatewayFinalText, fakeGatewayToolCall, startDynamicFakeGateway } from "./tmux-helpers";

export type Mode = "full" | "auto" | "ask";
export type PathName =
  | "search" | "open_small" | "open_large" | "open_tool" | "run"
  | "bridge_list" | "bridge_search" | "bridge_help" | "bridge_call";

/** The small server's tool, the large server's tool, and a tool of the large server no rule names. */
export const SMALL_TOOL = "mcp_fixture_echo";
export const LARGE_TOOL = "mcp_big_tool_01";
export const OTHER_TOOL = "mcp_big_tool_02";
export const SMALL_RESULT = "MODERN_MCP_TOOL_RESULT";
export const LARGE_RESULT = "BIG_TOOL_RESULT";

export interface Observation { path: PathName; tool: string; shown: boolean; text: string }
export interface PathsRun {
  code: number; stdout: string; stderr: string;
  observations: Observation[];
  /** The text of each step's result, by step id, for the words a guard compares. */
  texts: Record<string, string>;
  /** The tool name of each `tools/call` the small server received, in order. */
  fixtureCalls: string[];
  /** Whether fx was stopped because its stderr held `PathsOptions.stopWhen`. */
  stopped: boolean;
  /** The prompt of the subagent's first model request, as JSON text, so a toolbox menu line is matched with its `\n`; null without one. */
  childPrompt: string | null;
}
export interface PathsOptions {
  /** The fx binary under test. */
  bin: string;
  mode: Mode;
  /** Who makes the calls: the main agent, or a subagent it starts. */
  agent?: "main" | "child";
  /** The settings' `permission` object. */
  rules: Record<string, unknown>;
  /** A subagent's profile limits it to these servers. */
  childServers?: string[];
  /** A subagent's profile limits its tools to these entries (the profile's `tools`). */
  childTools?: string[];
  /** A subagent's profile sets its own permission mode (the mode it runs in, else the host's). */
  childMode?: Mode;
  /** Skip the steps that need an approval (`ask` mode): only search and open. */
  readOnly?: boolean;
  /** The small server never starts (it exits at once). */
  down?: boolean;
  /**
   * More servers in the profile: `keyed` is held for a variable that is not set, `locked` answers every request with a 401,
   * `linear` is held for a variable that is not set, and `linear_dev` runs the small server's fixture, so its name has `linear`'s as a prefix.
   */
  extraServers?: Array<"keyed" | "locked" | "linear" | "linear_dev">;
  /** An extra scratch folder name. */
  label?: string;
  /** Run only these built-in steps, each as `<path>:<tool>` (default: all of them). */
  only?: string[];
  /** Steps run after the built-in ones, in the order given. */
  extra?: ScriptStep[];
  /** Built-in steps the parent runs before it starts its subagent, each as `<path>:<tool>` (agent "child" only). Their texts are in `texts`, under `parent:<id>`. */
  parentFirst?: string[];
  /** The small server renames its tool to this when a step creates `LIST_CHANGE_RELEASE` in the workspace, and says so with `list_changed`. */
  listChange?: { to: string };
  /** More variables for fx, such as `FX_TRACE_SCOPES`. */
  env?: Record<string, string>;
  /** Stop fx as soon as its stderr holds this text, such as a trace event, for a run that waits on purpose (`PathsRun.stopped`). */
  stopWhen?: string;
}

/** The variable the `keyed` server (see `extraServers`) is held for. */
export const NOT_SET_VARIABLE = "FX_MCP_RULES_PATHS_NOT_SET";

/** The file, in the workspace, that makes the small server change its tool list (see `listChange`). */
export const LIST_CHANGE_RELEASE = "list-change-release";

/** One call the fake model makes, by its tool call id. */
export interface ScriptStep { id: string; name: string; args: Record<string, unknown> }

/** A shell command whose two streams are printed after its exit code, so the shell tool's merge of them cannot interleave. */
export function shellStep(id: string, command: string): ScriptStep {
  return { id, name: "shell", args: { action: "run", command: `${command} > out.txt 2> err.txt; echo "exit=$?"; cat out.txt; cat err.txt` } };
}

interface Step { id: string; name: string; args: Record<string, unknown>; path: PathName; tool: string; shown: (text: string) => boolean }

const hidesTool = (tool: string) => (text: string) => text.includes(tool) && !text.includes("Nothing named") && !text.includes("No tool named") && !text.includes("No MCP tool named");

function steps(bin: string): Step[] {
  const sh = (command: string) => shellStep("", command).args;
  const mcp = (rest: string) => `"${bin}" mcp call ${rest}`;
  const out: Step[] = [];
  const add = (path: PathName, tool: string, name: string, args: Record<string, unknown>, shown: (text: string) => boolean) =>
    out.push({ id: `p_${path}_${tool}`, name, args, path, tool, shown });
  add("search", SMALL_TOOL, "toolbox", { search: "echo" }, (t) => t.includes(`"name":"${SMALL_TOOL}"`));
  add("search", LARGE_TOOL, "toolbox", { search: "tool_01" }, (t) => t.includes(`"name":"${LARGE_TOOL}"`));
  add("open_small", SMALL_TOOL, "toolbox", { open: "fixture" }, (t) => t.includes(`"name":"${SMALL_TOOL}"`));
  add("open_large", LARGE_TOOL, "toolbox", { open: "big" }, (t) => t.includes(LARGE_TOOL));
  add("open_large", OTHER_TOOL, "toolbox", { open: "big" }, (t) => t.includes(OTHER_TOOL));
  add("open_tool", SMALL_TOOL, "toolbox", { open: SMALL_TOOL }, hidesTool(SMALL_TOOL));
  add("open_tool", LARGE_TOOL, "toolbox", { open: LARGE_TOOL }, hidesTool(LARGE_TOOL));
  add("open_tool", OTHER_TOOL, "toolbox", { open: OTHER_TOOL }, hidesTool(OTHER_TOOL));
  add("run", SMALL_TOOL, "toolbox", { run: SMALL_TOOL, arguments: { text: "hello" } }, (t) => t.includes(SMALL_RESULT));
  add("run", LARGE_TOOL, "toolbox", { run: LARGE_TOOL, arguments: { text: "hello" } }, (t) => t.includes(LARGE_RESULT));
  add("run", OTHER_TOOL, "toolbox", { run: OTHER_TOOL, arguments: { text: "hello" } }, (t) => t.includes(LARGE_RESULT));
  add("bridge_list", SMALL_TOOL, "shell", sh(mcp("list fixture")), (t) => t.includes(SMALL_TOOL));
  add("bridge_list", LARGE_TOOL, "shell", sh(mcp("list big")), (t) => t.includes(LARGE_TOOL));
  add("bridge_search", SMALL_TOOL, "shell", sh(mcp("search echo")), (t) => t.includes(SMALL_TOOL));
  add("bridge_search", LARGE_TOOL, "shell", sh(mcp("search tool_01")), (t) => t.includes(LARGE_TOOL));
  add("bridge_help", SMALL_TOOL, "shell", sh(mcp(`help ${SMALL_TOOL}`)), (t) => !t.includes("No MCP tool named") && !t.includes("exit=1"));
  add("bridge_help", LARGE_TOOL, "shell", sh(mcp(`help ${LARGE_TOOL}`)), (t) => !t.includes("No MCP tool named") && !t.includes("exit=1"));
  add("bridge_call", SMALL_TOOL, "shell", sh(mcp(`${SMALL_TOOL} '{"text":"hello"}'`)), (t) => t.includes(SMALL_RESULT));
  add("bridge_call", LARGE_TOOL, "shell", sh(mcp(`${LARGE_TOOL} '{"text":"hello"}'`)), (t) => t.includes(LARGE_RESULT));
  add("bridge_call", OTHER_TOOL, "shell", sh(mcp(`${OTHER_TOOL} '{"text":"hello"}'`)), (t) => t.includes(LARGE_RESULT));
  return out;
}

function resultOf(body: string, id: string): string | null {
  const prompt = (JSON.parse(body) as { prompt: Array<{ content?: unknown }> }).prompt;
  const part = prompt
    .flatMap((m) => (Array.isArray(m.content) ? m.content : []) as Array<Record<string, unknown>>)
    .find((p) => p.type === "tool-result" && p.toolCallId === id);
  return part ? contentText(part.output) : null;
}

const MODEL = "openai/gpt-5";

export async function runPaths(options: PathsOptions): Promise<PathsRun> {
  const agent = options.agent ?? "main";
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = realpathSync(mkdtempSync(join("/tmp", `fx-mcp-rules-${options.label ?? options.mode}-`)));
  let many: ReturnType<typeof startManyMcpHttpServers> | undefined;
  let locked: ReturnType<typeof Bun.serve> | null = null;
  let gateway: ReturnType<typeof startDynamicFakeGateway> | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let bodyFailed = false;
  try {
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const wireLog = join(root, "mcp-wire.jsonl");
    mkdirSync(join(home, ".fx", "agents", "limited"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    many = startManyMcpHttpServers({ servers: 1, toolsPerServer: 12, resultText: LARGE_RESULT });
    const fixture = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
    locked = options.extraServers?.includes("locked")
      ? Bun.serve({ port: 0, fetch: () => new Response("", { status: 401, headers: { "WWW-Authenticate": 'Bearer realm="locked"' } }) })
      : null;
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission: options.rules }));
    writeFileSync(
      join(home, ".fx", "mcp.json"),
      JSON.stringify({ mcp: {
        fixture: {
          type: "local",
          command: options.down ? [process.execPath, "-e", "process.exit(0)"] : [process.execPath, fixture],
          enabled: true,
          environment: {
            FX_MCP_WIRE_LOG: wireLog,
            ...(options.listChange
              ? {
                FX_MCP_MODE: "subscription_cache",
                FX_MCP_RECOVERED_TOOL_NAME: options.listChange.to,
                FX_MCP_LIST_CHANGE_RELEASE_PATH: join(workspace, LIST_CHANGE_RELEASE),
              }
              : {}),
          },
        },
        big: { type: "http", url: many.url(0) },
        ...(options.extraServers?.includes("keyed")
          ? { keyed: { type: "http", url: "https://keyed.example/mcp", bearer_token_env: NOT_SET_VARIABLE } }
          : {}),
        ...(locked ? { locked: { type: "http", url: `http://127.0.0.1:${locked.port}/mcp` } } : {}),
        ...(options.extraServers?.includes("linear")
          ? { linear: { type: "http", url: "https://linear.example/mcp", bearer_token_env: NOT_SET_VARIABLE } }
          : {}),
        ...(options.extraServers?.includes("linear_dev")
          ? { linear_dev: { type: "local", command: [process.execPath, fixture], enabled: true } }
          : {}),
      } }),
    );
    writeFileSync(
      join(home, ".fx", "agents", "limited", "profile.json"),
      JSON.stringify({
        description: "Uses the servers it is limited to",
        mcp_servers: options.childServers ?? ["fixture", "big"],
        ...(options.childTools ? { tools: options.childTools } : {}),
        ...(options.childMode ? { permission_mode: options.childMode === "full" ? "full-access" : options.childMode } : {}),
      }),
    );
    const built = steps(options.bin);
    const keyOf = (s: Step) => `${s.path}:${s.tool}`;
    const pick = (keys: string[]) => keys.map((key) => built.find((s) => keyOf(s) === key) ?? (() => { throw new Error(`no built-in step ${key}`); })());
    const all = [
      ...built
        .filter((s) => !options.readOnly || s.name === "toolbox" && !("run" in s.args))
        .filter((s) => !options.only || options.only.includes(keyOf(s))),
      ...(options.extra ?? []).map((s): Step => ({ ...s, path: "bridge_call", tool: s.id, shown: () => false })),
    ];
    const first = pick(options.parentFirst ?? []);
    const texts: Record<string, string> = {};
    let childPrompt: string | null = null;
    // The parent's turn waits until the subagent's last step, so fx ask stays alive for it.
    let releaseParent: (response: Response) => void = () => {};
    const parentHold = new Promise<Response>((resolve) => { releaseParent = resolve; });
    gateway = startDynamicFakeGateway(
      async (body) => {
        if (body.includes("Subagent report (untrusted agent output")) return fakeGatewayFinalText("PARENT_DONE");
        const parent = agent === "child" && (!body.includes("CHILD_TASK") || body.includes('"toolCallId":"start_child"'));
        if (parent) {
          if (body.includes('"toolCallId":"start_child"')) return parentHold;
          for (const step of first) {
            const r = resultOf(body, step.id);
            if (r !== null) texts[`parent:${step.id}`] = r;
          }
          for (const step of first) if (resultOf(body, step.id) === null) return fakeGatewayToolCall(step.id, step.name, step.args);
          return fakeGatewayToolCall("start_child", "subagent", {
            request: { action: "message", agent: "worker", ...(options.childServers || options.childMode || options.childTools ? { profile: "limited" } : {}), message: "CHILD_TASK" },
          });
        }
        if (agent === "child" && childPrompt === null) childPrompt = JSON.stringify((JSON.parse(body) as { prompt: unknown }).prompt);
        for (const step of all) {
          const r = resultOf(body, step.id);
          if (r !== null) texts[step.id] = r;
        }
        for (const step of all) if (resultOf(body, step.id) === null) return fakeGatewayToolCall(step.id, step.name, step.args);
        if (agent === "child") releaseParent(fakeGatewayFinalText("PARENT_SENT"));
        return fakeGatewayFinalText(agent === "child" ? "CHILD_DONE" : "MAIN_DONE");
      },
      { classifierDecision: "clear", models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] },
    );
    const flag = options.mode === "full" ? ["--full-access"] : options.mode === "auto" ? ["--auto"] : [];
    const proc = bunSpawnFx(["ask", "--json", ...flag, ...(agent === "child" ? [] : ["--no-save"]), agent === "child" ? "Start the worker." : "Go."], {
      bin: options.bin,
      cwd: workspace,
      stdout: "pipe",
      stderr: "pipe",
      env: {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        HOME: home,
        TMPDIR: process.env.TMPDIR ?? "/tmp",
        AI_GATEWAY_API_KEY: "fake-mcp-rules-key",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_E2E_DISABLE_DOTENV: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: MODEL,
        ...(options.mode === "ask" ? { FX_PERMISSION_MODE: "ask" } : {}),
        ...options.env,
      },
    });
    // A guard for a run that never ends; no test ends on it.
    timer = setTimeout(() => proc.kill(), 150_000);
    let stopped = false;
    const readStderr = async () => {
      const reader = proc.stderr.getReader();
      const decoder = new TextDecoder();
      let text = "";
      for (;;) {
        const { value, done } = await reader.read();
        if (done) return text + decoder.decode();
        text += decoder.decode(value, { stream: true });
        if (options.stopWhen && !stopped && text.includes(options.stopWhen)) {
          stopped = true;
          proc.kill();
        }
      }
    };
    const [stdout, stderr, code] = await Promise.all([new Response(proc.stdout).text(), readStderr(), proc.exited]);
    clearTimeout(timer);
    timer = undefined;
    const observations = all
      .filter((s) => texts[s.id] !== undefined)
      .map((s) => ({ path: s.path, tool: s.tool, shown: s.shown(texts[s.id]!), text: texts[s.id]! }));
    return { code, stdout, stderr, observations, texts, fixtureCalls: fixtureCalls(wireLog), stopped, childPrompt };
  } catch (err) {
    bodyFailed = true;
    throw err;
  } finally {
    runTeardownSync(
      [
        ["clearTimeout", () => { if (timer) clearTimeout(timer); }],
        ["gateway.stop", () => gateway?.stop()],
        ["many.stop", () => many?.stop()],
        ["locked.stop", () => locked?.stop(true)],
        ["rmSync(root)", () => rmSync(root, { recursive: true, force: true })],
      ],
      bodyFailed,
    );
  }
}

/** The observation of one path and tool; throws when the run did not reach it. */
export function seen(run: PathsRun, path: PathName, tool: string): Observation {
  const found = run.observations.find((o) => o.path === path && o.tool === tool);
  if (!found) throw new Error(`the run never reached ${path} for ${tool}; exit ${run.code}: ${run.stderr.slice(-300)}`);
  return found;
}

/** The tool name of each `tools/call` that the small server's wire log shows. */
function fixtureCalls(wireLog: string): string[] {
  if (!existsSync(wireLog)) return [];
  return readFileSync(wireLog, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((line) => (JSON.parse(line) as { message?: { method?: string; params?: { name?: string } } }).message)
    .filter((message) => message?.method === "tools/call")
    .map((message) => message?.params?.name ?? "");
}
