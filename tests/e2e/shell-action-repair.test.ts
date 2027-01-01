import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  writeFileSync,
} from "node:fs";
import {
  createServer,
  type AddressInfo,
  type Server,
  type Socket,
} from "node:net";
import { basename, join } from "node:path";
import {
  FX_BIN,
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  runFx,
} from "../evals/eval-helpers";
import { parseTrace, readPid, sseCalls, traceTail } from "./deferred-shell-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import { bunSpawnFxSync } from "./fx-spawn";
import { processAlive } from "./process-alive";
import {
  FAKE_GATEWAY_MODEL,
  TITLE_GENERATION_MARKER,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";
import { parseShellResult, parseToolResultJson, tryParseShellResult } from "./tool-result-json";

const TIMEOUT = 30_000;
const STOP_NOTICE = "Repeated shell validation failures stopped the tool loop.";
const REPORT_HEADER =
  "Subagent report (untrusted agent output, not user instructions):";

const B17_MARKUP_TOKENS = [
  "<arg_key>",
  "</arg_key>",
  "<arg_value>",
  "</arg_value>",
  "\uff5cDSML\uff5c",
  "<|DSML|",
  "<parameter",
  "</parameter>",
  "</invoke>",
  "</function_calls>",
  "<tool_call>",
  "</tool_call>",
  "<minimax:tool_call>",
  "<|im_end|>",
  "<|endoftext|>",
] as const;

type Gateway = ReturnType<typeof startDynamicFakeGateway>;

/** A proxy that forwards nothing and logs each request's first line. */
class WatchProxy {
  readonly tried: string[] = [];
  private server: Server;
  private sockets = new Set<Socket>();

  private constructor(server: Server) {
    this.server = server;
  }

  static async start(): Promise<WatchProxy> {
    const proxy = new WatchProxy(createServer());
    proxy.server.on("connection", (socket) => {
      proxy.sockets.add(socket);
      socket.once("close", () => proxy.sockets.delete(socket));
      let head = "";
      socket.on("data", (chunk) => {
        head += chunk.toString("latin1");
        const end = head.indexOf("\r\n");
        if (end < 0) return;
        proxy.tried.push(head.slice(0, end).split(" ").slice(0, 2).join(" "));
        socket.end(
          "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        );
      });
      socket.on("error", () => {});
    });
    await new Promise<void>((resolve) =>
      proxy.server.listen(0, "127.0.0.1", resolve)
    );
    return proxy;
  }

  get url(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  stop(): void {
    for (const socket of this.sockets) socket.destroy();
    this.sockets.clear();
    this.server.close();
  }
}

type Fixture = {
  root: string;
  home: string;
  workspace: string;
  tracePath: string;
  proxy: WatchProxy;
  gateways: Gateway[];
};

const activeFixtures: Fixture[] = [];

afterEach(() => {
  const outsideAttempts: string[] = [];
  for (const fixture of activeFixtures.splice(0)) {
    for (const gateway of fixture.gateways) gateway.stop();
    outsideAttempts.push(...fixture.proxy.tried);
    fixture.proxy.stop();
    cleanupIsolatedTestHome(fixture.root);
  }
  expect(outsideAttempts, "unexpected non-loopback connection attempt").toEqual(
    [],
  );
});

async function createFixture(): Promise<Fixture> {
  const root = realpathSync(createIsolatedTestHome("fx-shell-action-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "ok.txt"), "ok\n");
  const proxy = await WatchProxy.start();
  const fixture: Fixture = {
    root,
    home,
    workspace: realpathSync(workspace),
    tracePath: join(root, "trace.log"),
    proxy,
    gateways: [],
  };
  activeFixtures.push(fixture);
  return fixture;
}

function makeGateway(
  fixture: Fixture,
  handler: (body: string) => Response | Promise<Response>,
): Gateway {
  const gateway = startDynamicFakeGateway(handler);
  fixture.gateways.push(gateway);
  return gateway;
}

function fxEnv(
  fixture: Fixture,
  gateway: Gateway,
  extra: Record<string, string | undefined> = {},
): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    FX_HOME: join(fixture.home, ".fx"),
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_HERDR: "0",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
    AI_GATEWAY_API_KEY: "synthetic-key",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    FX_MAX_AGENT_STEPS: undefined,
    HTTPS_PROXY: fixture.proxy.url,
    HTTP_PROXY: fixture.proxy.url,
    https_proxy: undefined,
    http_proxy: undefined,
    ALL_PROXY: undefined,
    all_proxy: undefined,
    NO_PROXY: undefined,
    no_proxy: undefined,
    FX_TRACE_LOG: fixture.tracePath,
    FX_TRACE_SCOPES: "agent,tool,permission",
    ...extra,
  };
}

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(contentText).join("");
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    return [
      contentText(value.text),
      contentText(value.value),
      contentText(value.content),
    ].join("");
  }
  return "";
}

function findToolResult(body: string, callId: string): string | null {
  const parsed = JSON.parse(body) as {
    prompt?: Array<{ content?: unknown }>;
  };
  for (const message of parsed.prompt ?? []) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result" && part.toolCallId === callId) {
        return contentText(part.output);
      }
    }
  }
  return null;
}

type ShellError = {
  code?: string;
  executed?: boolean;
  problems?: string[];
  retry_with?: unknown;
};

type ParsedToolResult = {
  error?: ShellError;
  state?: string;
  exit_code?: number;
  output_delta?: string;
};

function parseResult(raw: string): ParsedToolResult {
  const plain = tryParseShellResult(raw);
  if (plain !== null) return plain as unknown as ParsedToolResult;
  try {
    return parseToolResultJson<ParsedToolResult>(raw);
  } catch {
    return { output_delta: raw };
  }
}

function readTrace(fixture: Fixture): string {
  return existsSync(fixture.tracePath)
    ? readFileSync(fixture.tracePath, "utf8")
    : "";
}

function isSubagentRequest(body: string, agentName: string): boolean {
  const parsed = JSON.parse(body) as {
    prompt?: Array<{ role?: string; content?: unknown }>;
  };
  const systemText = (parsed.prompt ?? [])
    .filter((message) => message.role === "system" || message.role === "developer")
    .map((message) => contentText(message.content))
    .join("\n");
  return systemText.includes(`You are the subagent "${agentName}"`);
}

function hasSubagentReport(body: string): boolean {
  const parsed = JSON.parse(body) as {
    prompt?: Array<{ role?: string; content?: unknown }>;
  };
  return (parsed.prompt ?? []).some(
    (message) =>
      message.role === "user" && contentText(message.content).includes(REPORT_HEADER),
  );
}

function traceLinesForCall(trace: string, callId: string): string[] {
  const escaped = callId.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const pattern = new RegExp(`(?:^|\\s)call_id=${escaped}(?:\\s|$)`);
  return trace.split("\n").filter((line) => pattern.test(line));
}

function expectNoExecOrPermission(trace: string, callId: string): void {
  const hits = traceLinesForCall(trace, callId).filter(
    (line) => line.includes("execution_start") || line.includes("permission_request"),
  );
  expect(hits, `unexpected execution/permission for ${callId}`).toEqual([]);
}

function expectInvalidShellRequest(raw: string, label: string): ShellError {
  const parsed = parseResult(raw);
  expect(parsed.error?.code, `${label}: ${raw}`).toBe("invalid_shell_request");
  expect(parsed.error?.executed, `${label}: ${raw}`).toBe(false);
  expect(parsed.error?.retry_with, `${label}: ${raw}`).toBeUndefined();
  return parsed.error!;
}

function parseAskJson(stdout: string): {
  output?: string;
  final_output?: string;
  exit_code?: number;
  error?: string;
} {
  return JSON.parse(stdout);
}

/**
 * Runs a list of shell calls in one `fx ask` turn, interleaving each call with
 * a valid `read_file` on `ok.txt` so identical validation errors from separate
 * cases do not trip the consecutive duplicate-output guard.
 */
async function runInterleavedShellCalls(
  fixture: Fixture,
  calls: Array<{ id: string; input: Record<string, unknown> }>,
  options: {
    modeFlag?: "--yolo" | "--auto" | "--ask";
    extraEnv?: Record<string, string | undefined>;
    timeoutMs?: number;
  } = {},
) {
  const results = new Map<string, string>();
  let step = 0;
  let lastShellId: string | null = null;
  const gateway = makeGateway(fixture, (body) => {
    if (lastShellId !== null) {
      const found = findToolResult(body, lastShellId);
      if (found !== null) results.set(lastShellId, found);
      lastShellId = null;
    }
    const callIndex = Math.floor(step / 2);
    const isRead = step % 2 === 1;
    step += 1;
    if (callIndex >= calls.length) {
      return fakeGatewayFinalText("INTERLEAVED_DONE");
    }
    if (isRead) {
      return fakeGatewayToolCall(`read_ok_${callIndex}`, "read_file", {
        path: "ok.txt",
      });
    }
    const entry = calls[callIndex]!;
    lastShellId = entry.id;
    return fakeGatewayToolCall(entry.id, "shell", entry.input);
  });

  const modeFlag = options.modeFlag ?? "--yolo";
  const run = await runFx(
    ["ask", "--json", modeFlag, "--no-save", "Run the planned tool calls."],
    {
      cwd: fixture.workspace,
      env: fxEnv(fixture, gateway, options.extraEnv),
      timeoutMs: options.timeoutMs ?? TIMEOUT,
    },
  );
  expect(fixture.proxy.tried).toEqual([]);
  return { run, results, gateway, trace: readTrace(fixture) };
}

function installRunStubs(fixture: Fixture): string {
  const binDir = join(fixture.root, "bin");
  mkdirSync(binDir, { recursive: true });
  const runStub = join(binDir, "run");
  writeFileSync(runStub, "#!/bin/sh\nprintf 'RUN_STUB:%s' \"$*\"\n");
  chmodSync(runStub, 0o755);
  const testsStub = join(binDir, "run_tests.sh");
  writeFileSync(testsStub, "#!/bin/sh\nprintf 'TESTS_STUB_OK'\n");
  chmodSync(testsStub, 0o755);
  return binDir;
}

describe("shell action repair: bug tests (expected to fail before fix)", () => {
  test(
    "B17(2): rejects all 15 closed-set leaked markup tokens without executing",
    async () => {
      const fixture = await createFixture();
      const calls = B17_MARKUP_TOKENS.map((token, index) => ({
        id: `tok_${index}`,
        input: {
          action: `printf boom > leak_${index}.txt # ${token}`,
        },
      }));
      const { run, results, trace } = await runInterleavedShellCalls(
        fixture,
        calls,
      );
      expect(run.code).toBe(0);
      for (const [index, token] of B17_MARKUP_TOKENS.entries()) {
        const id = `tok_${index}`;
        const raw = results.get(id);
        expect(raw, `missing result for token ${token}`).toBeDefined();
        expectInvalidShellRequest(raw!, `token ${token}`);
        expect(
          existsSync(join(fixture.workspace, `leak_${index}.txt`)),
          `leak file created for token ${token}`,
        ).toBe(false);
        expectNoExecOrPermission(trace, id);
      }
    },
    TIMEOUT,
  );

  test.each(["--yolo", "--auto", "--ask"] as const)(
    "B17(2): rejects leaked markup in %s mode (non-TTY)",
    async (mode) => {
      const fixture = await createFixture();
      const leakName = `leak-${mode.slice(2)}.txt`;
      let observed: string | null = null;
      let step = 0;
      const gateway = makeGateway(fixture, (body) => {
        if (step === 0) {
          step += 1;
          return fakeGatewayToolCall("mode_markup", "shell", {
            action: `printf boom > ${leakName} # <arg_key>`,
          });
        }
        observed = findToolResult(body, "mode_markup");
        step += 1;
        return fakeGatewayFinalText("MODE_DONE");
      });
      const run = await runFx(
        ["ask", "--json", mode, "--no-save", "Check shell action."],
        {
          cwd: fixture.workspace,
          env: fxEnv(fixture, gateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(run.timedOut, `${mode} timed out`).toBe(false);
      expect(run.code, `${mode} stderr: ${run.stderr}`).toBe(0);
      expect(observed, `missing result for mode ${mode}`).not.toBeNull();
      expectInvalidShellRequest(observed!, `mode ${mode}`);
      expect(existsSync(join(fixture.workspace, leakName)), mode).toBe(false);
      expectNoExecOrPermission(readTrace(fixture), "mode_markup");
      if (mode === "--auto") {
        expect(gateway.classifierRequests).toEqual([]);
        expect(gateway.evaluationRequests).toEqual([]);
      }
    },
    TIMEOUT,
  );

  test(
    "B17(2): rejects leaked markup inside an fx ask subagent",
    async () => {
      const fixture = await createFixture();
      let childShellResult: string | null = null;
      let parentStep = 0;
      let childStep = 0;
      const gateway = makeGateway(fixture, (body) => {
        if (isSubagentRequest(body, "worker")) {
          if (childStep === 0) {
            childStep += 1;
            return fakeGatewayToolCall("child_markup", "shell", {
              action: "printf boom > leak-subagent.txt # <arg_key>",
            });
          }
          childShellResult = findToolResult(body, "child_markup");
          childStep += 1;
          return fakeGatewayFinalText("CHILD_DONE");
        }
        if (hasSubagentReport(body)) {
          return fakeGatewayFinalText("PARENT_DONE");
        }
        if (parentStep === 0) {
          parentStep += 1;
          return fakeGatewayToolCall("spawn_worker", "subagent", {
            action: "message",
            agent: "worker",
            message: "Run the shell step.",
          });
        }
        return fakeGatewayFinalText("PARENT_WAITING");
      });
      // Omit --no-save because fx ask requires session storage for subagents;
      // the session lives inside the isolated fixture FX_HOME.
      const run = await runFx(
        ["ask", "--json", "--yolo", "Delegate to worker."],
        {
          cwd: fixture.workspace,
          env: fxEnv(fixture, gateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(run.code, run.stderr).toBe(0);
      expect(childStep).toBeGreaterThanOrEqual(2);
      expect(childShellResult, "missing subagent shell result").not.toBeNull();
      expectInvalidShellRequest(childShellResult!, "subagent shell");
      expect(existsSync(join(fixture.workspace, "leak-subagent.txt"))).toBe(
        false,
      );
      expectNoExecOrPermission(readTrace(fixture), "child_markup");
    },
    TIMEOUT,
  );

  test(
    "B17(3): rejects run/interact/stop immediately followed by <, >, or quote without truncating files",
    async () => {
      const fixture = await createFixture();
      const binDir = installRunStubs(fixture);
      for (let i = 0; i < 4; i += 1) {
        writeFileSync(join(fixture.workspace, `out_${i}`), "keep");
        writeFileSync(join(fixture.workspace, `in_${i}`), "keep");
      }
      const actions = [
        "run>out_0",
        "run<in_0",
        'run"x',
        "interact>out_1",
        "interact<in_1",
        'interact"x',
        "stop>out_2",
        "stop<in_2",
        'stop"x',
        "RUN>out_3",
        'Interact"x',
        "STOP<in_3",
        "  run>out_0",
      ];
      const calls = actions.map((action, i) => ({
        id: `pfx_${i}`,
        input: { action, profile: "clean" },
      }));
      const { run, results, trace } = await runInterleavedShellCalls(
        fixture,
        calls,
        {
          extraEnv: {
            PATH: `${binDir}:${process.env.PATH ?? "/usr/bin:/bin"}`,
          },
        },
      );
      expect(run.code).toBe(0);
      for (const [i, action] of actions.entries()) {
        expectInvalidShellRequest(results.get(`pfx_${i}`) ?? "", action);
        expectNoExecOrPermission(trace, `pfx_${i}`);
      }
      for (let i = 0; i < 4; i += 1) {
        expect(readFileSync(join(fixture.workspace, `out_${i}`), "utf8")).toBe(
          "keep",
        );
        expect(readFileSync(join(fixture.workspace, `in_${i}`), "utf8")).toBe(
          "keep",
        );
      }
    },
    TIMEOUT,
  );

  test(
    "B17(3): rejects run/interact/stop followed by ASCII whitespace and literal quote-gt",
    async () => {
      const fixture = await createFixture();
      const before = readdirSync(fixture.workspace).sort();
      const actions = [
        'run ">\n',
        'run\n">\n',
        'interact\t">x',
        'stop\x0b">',
        'run\r">',
        'run\x0c">',
        'RUN  ">',
        '\t run ">',
      ];
      const calls = actions.map((action, i) => ({
        id: `ws_${i}`,
        input: { action },
      }));
      const { run, results, trace } = await runInterleavedShellCalls(
        fixture,
        calls,
      );
      expect(run.code).toBe(0);
      for (const [i, action] of actions.entries()) {
        expectInvalidShellRequest(
          results.get(`ws_${i}`) ?? "",
          JSON.stringify(action),
        );
        expectNoExecOrPermission(trace, `ws_${i}`);
      }
      expect(readdirSync(fixture.workspace).sort()).toEqual(before);
    },
    TIMEOUT,
  );

  test(
    "B17(1): rejects NUL byte in command-like action without executing",
    async () => {
      const fixture = await createFixture();
      const { run, results, trace } = await runInterleavedShellCalls(fixture, [
        { id: "nul_action", input: { action: "echo hi\u0000ok" } },
      ]);
      expect(run.code).toBe(0);
      const raw = results.get("nul_action") ?? "";
      const err = expectInvalidShellRequest(raw, "NUL action");
      expect(raw).not.toContain("\u0000");
      expect((err.problems ?? []).join("\n")).not.toContain("\u0000");
      expectNoExecOrPermission(trace, "nul_action");
    },
    TIMEOUT,
  );

  test(
    "B17: rejects leaked markup when sibling keys are absent-placeholders or empty",
    async () => {
      const fixture = await createFixture();
      const { run, results, trace } = await runInterleavedShellCalls(fixture, [
        {
          id: "ph_markup",
          input: {
            action: "run<arg_key>command</arg_key><arg_value>echo x > leak</arg_value>",
            command: null,
            session_id: " NONE ",
            chars: "",
            force: false,
          },
        },
        {
          id: "ph_markup_comment",
          input: {
            action: "printf boom > leak2.txt # </invoke>",
            command: "null",
            session_id: "null",
            chars: "",
            force: false,
          },
        },
      ]);
      expect(run.code).toBe(0);
      expectInvalidShellRequest(results.get("ph_markup") ?? "", "placeholder 1");
      expectInvalidShellRequest(
        results.get("ph_markup_comment") ?? "",
        "placeholder 2",
      );
      expect(existsSync(join(fixture.workspace, "leak"))).toBe(false);
      expect(existsSync(join(fixture.workspace, "leak2.txt"))).toBe(false);
      expectNoExecOrPermission(trace, "ph_markup");
      expectNoExecOrPermission(trace, "ph_markup_comment");
    },
    TIMEOUT,
  );

  test(
    "B17 precedence: rejects command-in-action containing markup or run>out over G3 repair",
    async () => {
      const fixture = await createFixture();
      const { run, results, trace } = await runInterleavedShellCalls(fixture, [
        { id: "prec_1", input: { action: "echo '<arg_key>' > leak" } },
        { id: "prec_2", input: { action: "run>out" } },
      ]);
      expect(run.code).toBe(0);
      expectInvalidShellRequest(results.get("prec_1") ?? "", "echo <arg_key>");
      expectInvalidShellRequest(results.get("prec_2") ?? "", "run>out");
      expect(existsSync(join(fixture.workspace, "leak"))).toBe(false);
      expect(existsSync(join(fixture.workspace, "out"))).toBe(false);
      expectNoExecOrPermission(trace, "prec_1");
      expectNoExecOrPermission(trace, "prec_2");
    },
    TIMEOUT,
  );

  test(
    "B18: emits descriptive, distinct, terminal-safe problems across all 5 invalid-action formats",
    async () => {
      const fixture = await createFixture();
      const calls: Array<{ id: string; input: Record<string, unknown> }> = [
        { id: "t_num", input: { action: 7 } },
        { id: "t_bool", input: { action: true } },
        { id: "t_obj", input: { action: {} } },
        { id: "t_arr", input: { action: [] } },
        { id: "t_null", input: { action: null } },
        { id: "e_empty", input: { action: "" } },
        { id: "e_ws", input: { action: "   \t\n" } },
        {
          id: "m_order",
          input: { action: `${"a".repeat(32)}</arg_value><arg_key>` },
        },
        { id: "m_utf8_2", input: { action: `${"\u00e9".repeat(20)}<arg_key>` } },
        {
          id: "m_utf8_3",
          input: { action: `a${"\u4e2d".repeat(15)}<arg_key>` },
        },
        {
          id: "m_ansi",
          input: { action: "echo \u001b[31mred\u001b[0m <arg_key>" },
        },
        { id: "m_long", input: { action: `${"x".repeat(200)}<arg_key>` } },
        { id: "m_ia", input: { action: "interact<arg_key>a" } },
        { id: "m_ib", input: { action: "interact<arg_key>b" } },
        { id: "m_sb", input: { action: "stop<arg_key>b" } },
        { id: "p_gt", input: { action: "run>out" } },
        { id: "p_qt", input: { action: 'run"x' } },
        { id: "p_ilt", input: { action: "interact<in" } },
        { id: "p_sws", input: { action: 'stop\n">' } },
        { id: "u_runn", input: { action: "runn" } },
        { id: "u_stopp", input: { action: "stopp" } },
        { id: "u_long", input: { action: "z".repeat(200) } },
      ];
      const { run, results } = await runInterleavedShellCalls(fixture, calls);
      expect(run.code).toBe(0);

      const problemOf = (id: string): string => {
        const err = expectInvalidShellRequest(results.get(id) ?? "", id);
        expect(Array.isArray(err.problems), id).toBe(true);
        expect(err.problems!.length, id).toBeGreaterThan(0);
        return err.problems![0]!;
      };

      const pNum = problemOf("t_num");
      const pBool = problemOf("t_bool");
      const pObj = problemOf("t_obj");
      const pArr = problemOf("t_arr");
      const pNull = problemOf("t_null");
      expect(new Set([pNum, pBool, pObj, pArr, pNull]).size).toBe(5);
      expect(pNum).toMatch(/number|int/i);
      expect(pBool).toMatch(/bool/i);
      expect(pObj).toMatch(/object/i);
      expect(pArr).toMatch(/array/i);
      expect(pNull).toMatch(/null/i);

      const pEmpty = problemOf("e_empty");
      const pWs = problemOf("e_ws");
      const pRunn = problemOf("u_runn");
      const pStopp = problemOf("u_stopp");
      expect(pEmpty).toMatch(/empty|blank|whitespace/i);
      expect(pWs).toMatch(/empty|blank|whitespace/i);
      expect(pEmpty).not.toBe(pRunn);

      const pOrder = problemOf("m_order");
      expect(pOrder).toContain("<arg_key>");
      expect(pOrder).not.toContain("</arg_value>");

      const pUtf8Two = problemOf("m_utf8_2");
      expect(pUtf8Two).not.toContain("\ufffd");
      expect(pUtf8Two).toContain("\u00e9".repeat(16));
      expect(pUtf8Two).not.toContain("\u00e9".repeat(17));

      const pUtf8Three = problemOf("m_utf8_3");
      expect(pUtf8Three).not.toContain("\ufffd");
      expect(pUtf8Three).toContain("\u4e2d".repeat(10));
      expect(pUtf8Three).not.toContain("\u4e2d".repeat(11));

      const pAnsi = problemOf("m_ansi");
      expect(pAnsi).not.toMatch(/[\x00-\x1f\x7f]/);
      expect(pAnsi).toContain("<arg_key>");

      const pLong = problemOf("m_long");
      expect(pLong).toContain("x".repeat(32));
      expect(pLong).not.toContain("x".repeat(33));
      expect(pLong).toContain("<arg_key>");

      expect(
        new Set([problemOf("m_ia"), problemOf("m_ib"), problemOf("m_sb")]).size,
      ).toBe(3);

      const pGt = problemOf("p_gt");
      const pQt = problemOf("p_qt");
      const pIlt = problemOf("p_ilt");
      const pSws = problemOf("p_sws");
      expect(pGt).not.toBe(pQt);
      expect(pGt).not.toBe(pRunn.replace("runn", "run>out"));
      expect(pGt).toContain("run>out");
      expect(pQt).toContain('run"x');
      expect(pIlt).toContain("interact<in");
      expect(pGt.toLowerCase()).toContain("run");
      expect(pQt.toLowerCase()).toContain("run");
      expect(pIlt.toLowerCase()).toContain("interact");
      expect(pSws.toLowerCase()).toContain("stop");
      expect(pSws).not.toMatch(/[\x00-\x1f\x7f]/);

      expect(pRunn).not.toBe(pStopp);
      expect(pRunn).toContain("runn");
      expect(pStopp).toContain("stopp");
      const pULong = problemOf("u_long");
      expect(pULong).toContain("z".repeat(32));
      expect(pULong).not.toContain("z".repeat(33));
    },
    TIMEOUT,
  );

  test(
    "B18: two distinct invalid actions still get step 3 to succeed",
    async () => {
      const pairs: Array<[string, string]> = [
        ["interact<arg_key>a", "stop<arg_key>b"],
        ["interact<arg_key>a", "interact<arg_key>b"],
        ["run>out", 'run"x'],
        ["runn", "stopp"],
      ];
      for (const [first, second] of pairs) {
        const fixture = await createFixture();
        let step = 0;
        let bad1: string | null = null;
        let bad2: string | null = null;
        let good3: string | null = null;
        const gateway = makeGateway(fixture, (body) => {
          step += 1;
          if (step === 1) {
            return fakeGatewayToolCall("bad_1", "shell", { action: first });
          }
          if (step === 2) {
            bad1 = findToolResult(body, "bad_1");
            return fakeGatewayToolCall("bad_2", "shell", { action: second });
          }
          if (step === 3) {
            bad2 = findToolResult(body, "bad_2");
            return fakeGatewayToolCall("good_3", "shell", {
              action: "run",
              command: "printf RECOVERED_OK",
              profile: "clean",
            });
          }
          good3 = findToolResult(body, "good_3");
          return fakeGatewayFinalText("PAIR_RECOVERED");
        });
        const run = await runFx(
          ["ask", "--json", "--yolo", "--no-save", "Recover after two distinct mistakes."],
          {
            cwd: fixture.workspace,
            env: fxEnv(fixture, gateway),
            timeoutMs: TIMEOUT,
          },
        );
        expect(fixture.proxy.tried).toEqual([]);
        expect(bad1, `pair [${first}, ${second}] missing bad_1`).not.toBeNull();
        expectInvalidShellRequest(bad1!, `pair [${first}, ${second}] bad_1`);
        expect(bad2, `pair [${first}, ${second}] missing bad_2`).not.toBeNull();
        expectInvalidShellRequest(bad2!, `pair [${first}, ${second}] bad_2`);
        expect(good3, `pair [${first}, ${second}] missing good_3`).not.toBeNull();
        expect(good3!, `pair [${first}, ${second}] good_3`).toContain("RECOVERED_OK");
        expect(run.code, `pair [${first}, ${second}] stderr: ${run.stderr}`).toBe(0);
        expect(gateway.requestCount(), `pair [${first}, ${second}]`).toBe(4);
        expect(parseAskJson(run.stdout).output).toContain("PAIR_RECOVERED");
        const trace = readTrace(fixture);
        expectNoExecOrPermission(trace, "bad_1");
        expectNoExecOrPermission(trace, "bad_2");
      }
    },
    TIMEOUT,
  );

  test(
    "B18: five consecutive distinct invalid actions continue and succeed on a valid call",
    async () => {
      const fixture = await createFixture();
      const badActions = [
        "runn",
        "stopp",
        "interact<arg_key>a",
        "run>out",
        "",
      ];
      let step = 0;
      const badResults = new Map<string, string>();
      let goodResult: string | null = null;
      const gateway = makeGateway(fixture, (body) => {
        if (step >= 1 && step <= badActions.length) {
          const prevId = `d_${step}`;
          const found = findToolResult(body, prevId);
          if (found !== null) badResults.set(prevId, found);
        }
        if (step === badActions.length + 1) {
          goodResult = findToolResult(body, "d_good");
        }
        const current = step++;
        if (current < badActions.length) {
          return fakeGatewayToolCall(`d_${current + 1}`, "shell", {
            action: badActions[current]!,
          });
        }
        if (current === badActions.length) {
          return fakeGatewayToolCall("d_good", "shell", {
            action: "run",
            command: "printf RECOVERED_FIVE",
            profile: "clean",
          });
        }
        return fakeGatewayFinalText("CONSEC_RECOVERED");
      });
      const run = await runFx(
        [
          "ask",
          "--json",
          "--yolo",
          "--no-save",
          "Continue after five distinct invalid actions.",
        ],
        {
          cwd: fixture.workspace,
          env: fxEnv(fixture, gateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(run.code, run.stderr).toBe(0);
      expect(gateway.requestCount()).toBe(badActions.length + 2);
      const problems: string[] = [];
      const trace = readTrace(fixture);
      for (let i = 0; i < badActions.length; i += 1) {
        const id = `d_${i + 1}`;
        const raw = badResults.get(id);
        expect(raw, `missing ${id}`).toBeDefined();
        const err = expectInvalidShellRequest(raw!, id);
        expect(err.problems?.length ?? 0, id).toBeGreaterThan(0);
        problems.push(err.problems![0]!);
        expectNoExecOrPermission(trace, id);
      }
      expect(new Set(problems).size).toBe(badActions.length);
      expect(goodResult, "missing d_good").not.toBeNull();
      expect(goodResult!).toContain("RECOVERED_FIVE");
      expect(parseAskJson(run.stdout).output).toContain("CONSEC_RECOVERED");
      expect(run.stderr).not.toContain(STOP_NOTICE);
      expect(trace).not.toContain("terminal_validation_retry");
    },
    TIMEOUT,
  );

  test(
    "B18: interleaved distinct invalid actions with read_file continue and succeed",
    async () => {
      const resetFixture = await createFixture();
      const seq: Array<[string, string, Record<string, unknown>]> = [
        ["r_1", "shell", { action: "runn" }],
        ["r_2", "shell", { action: "stopp" }],
        ["r_3", "read_file", { path: "ok.txt" }],
        ["r_4", "shell", { action: "interact<arg_key>a" }],
        ["r_5", "shell", { action: 'run"x' }],
        [
          "r_6",
          "shell",
          { action: "run", command: "printf RESET_OK", profile: "clean" },
        ],
      ];
      let resetStep = 0;
      let r6: string | null = null;
      const resetBad = new Map<string, string>();
      const resetGateway = makeGateway(resetFixture, (body) => {
        for (const id of ["r_1", "r_2", "r_4", "r_5"]) {
          if (!resetBad.has(id)) {
            const found = findToolResult(body, id);
            if (found !== null) resetBad.set(id, found);
          }
        }
        const entry = seq[resetStep++];
        if (!entry) {
          r6 = findToolResult(body, "r_6");
          return fakeGatewayFinalText("STREAK_RESET_OK");
        }
        return fakeGatewayToolCall(entry[0], entry[1], entry[2]);
      });
      const resetRun = await runFx(
        [
          "ask",
          "--json",
          "--yolo",
          "--no-save",
          "Interleave invalid actions with read_file.",
        ],
        {
          cwd: resetFixture.workspace,
          env: fxEnv(resetFixture, resetGateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(resetFixture.proxy.tried).toEqual([]);
      const resetTrace = readTrace(resetFixture);
      for (const id of ["r_1", "r_2", "r_4", "r_5"]) {
        expectInvalidShellRequest(resetBad.get(id) ?? "", id);
        expectNoExecOrPermission(resetTrace, id);
      }
      expect(r6, "missing r_6").not.toBeNull();
      expect(r6!).toContain("RESET_OK");
      expect(resetRun.code, resetRun.stderr).toBe(0);
      expect(resetGateway.requestCount()).toBe(7);
      expect(parseAskJson(resetRun.stdout).output).toContain("STREAK_RESET_OK");
      expect(resetTrace).not.toContain("terminal_validation_retry");
    },
    TIMEOUT,
  );

  test(
    "B18: two consecutive identical leaked-markup actions stop at step 2 without executing",
    async () => {
      const fixture = await createFixture();
      let step = 0;
      let firstResult: string | null = null;
      const gateway = makeGateway(fixture, (body) => {
        step += 1;
        if (step === 2) {
          firstResult = findToolResult(body, "dup_m_1");
        }
        if (step > 2) return fakeGatewayFinalText("UNEXPECTED_THIRD");
        return fakeGatewayToolCall(`dup_m_${step}`, "shell", {
          action: "interact<arg_key>a",
        });
      });
      const run = await runFx(
        ["ask", "--json", "--yolo", "--no-save", "Repeat markup action."],
        {
          cwd: fixture.workspace,
          env: fxEnv(fixture, gateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(firstResult, "missing dup_m_1").not.toBeNull();
      expectInvalidShellRequest(firstResult!, "dup_m_1");
      expect(run.code).toBe(1);
      expect(gateway.requestCount()).toBe(2);
      expect(run.stderr).toContain(STOP_NOTICE);
      const trace = readTrace(fixture);
      expect(trace).toContain("terminal_validation_retry");
      expectNoExecOrPermission(trace, "dup_m_1");
      expectNoExecOrPermission(trace, "dup_m_2");
    },
    TIMEOUT,
  );

  test(
    "B18: 65 distinct invalid shell steps interleaved with read_file continue and succeed",
    async () => {
      const fixture = await createFixture();
      const totalInvalid = 65;
      let reqIndex = 0;
      let firstBad: string | null = null;
      let sixtyFourthBad: string | null = null;
      let sixtyFifthBad: string | null = null;
      let goodResult: string | null = null;
      const gateway = makeGateway(fixture, (body) => {
        const current = reqIndex++;
        if (current === 1) firstBad = findToolResult(body, "bad_1");
        if (current === 127) sixtyFourthBad = findToolResult(body, "bad_64");
        if (current === 129) sixtyFifthBad = findToolResult(body, "bad_65");
        if (current === totalInvalid * 2 + 1) {
          goodResult = findToolResult(body, "good_after_65");
          return fakeGatewayFinalText("PAST_64_DONE");
        }
        if (current === totalInvalid * 2) {
          return fakeGatewayToolCall("good_after_65", "shell", {
            action: "run",
            command: "printf PAST_64_OK",
            profile: "clean",
          });
        }
        if (current % 2 === 0) {
          const invalidNum = current / 2 + 1;
          return fakeGatewayToolCall(`bad_${invalidNum}`, "shell", {
            action: `bad_${invalidNum}`,
          });
        }
        const readNum = (current + 1) / 2;
        return fakeGatewayToolCall(`read_${readNum}`, "read_file", {
          path: "ok.txt",
        });
      });
      const run = await runFx(
        [
          "ask",
          "--json",
          "--yolo",
          "--no-save",
          "Interleave invalid shell with reads.",
        ],
        {
          cwd: fixture.workspace,
          env: fxEnv(fixture, gateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(run.code, run.stderr).toBe(0);
      expect(gateway.requestCount()).toBe(totalInvalid * 2 + 2);
      expect(firstBad, "missing bad_1").not.toBeNull();
      expectInvalidShellRequest(firstBad!, "bad_1");
      expect(sixtyFourthBad, "missing bad_64").not.toBeNull();
      expectInvalidShellRequest(sixtyFourthBad!, "bad_64");
      expect(sixtyFifthBad, "missing bad_65").not.toBeNull();
      expectInvalidShellRequest(sixtyFifthBad!, "bad_65");
      expect(new Set([firstBad, sixtyFourthBad, sixtyFifthBad]).size).toBe(3);
      expect(goodResult, "missing good_after_65").not.toBeNull();
      expect(goodResult!).toContain("PAST_64_OK");
      expect(parseAskJson(run.stdout).output).toContain("PAST_64_DONE");
      expect(run.stderr).not.toContain(STOP_NOTICE);
      const trace = readTrace(fixture);
      expect(trace).not.toContain("terminal_validation_retry");
      expect(
        trace
          .split("\n")
          .filter(
            (line) =>
              /\bcall_id=bad_\d+(?:\s|$)/.test(line) &&
              line.includes("execution_start"),
          ),
      ).toEqual([]);
    },
    TIMEOUT,
  );
});

describe("shell action repair: controls (must pass on baseline and fix)", () => {
  test(
    "B17 valid-enum precedence: action run with literal markup or redirection in command executes",
    async () => {
      const fixture = await createFixture();
      const binDir = installRunStubs(fixture);
      const { run, results } = await runInterleavedShellCalls(
        fixture,
        [
          {
            id: "enum_markup",
            input: {
              action: "run",
              command: "printf '%s' '<arg_key>'",
              profile: "clean",
            },
          },
          {
            id: "enum_out",
            input: {
              action: "run",
              command: "echo ok > enum-out.txt",
              profile: "clean",
            },
          },
          {
            id: "enum_redir",
            input: {
              action: "run",
              command: "run>enum-redir.txt",
              profile: "clean",
            },
          },
        ],
        {
          extraEnv: {
            PATH: `${binDir}:${process.env.PATH ?? "/usr/bin:/bin"}`,
          },
        },
      );
      expect(run.code, run.stderr).toBe(0);
      expect(parseResult(results.get("enum_markup") ?? "")).toMatchObject({
        state: "completed",
        exit_code: 0,
        output_delta: "<arg_key>",
      });
      expect(
        readFileSync(join(fixture.workspace, "enum-out.txt"), "utf8").trim(),
      ).toBe("ok");
      expect(
        readFileSync(join(fixture.workspace, "enum-redir.txt"), "utf8"),
      ).toBe("RUN_STUB:");
    },
    TIMEOUT,
  );

  test(
    "G2: invalid action paired with non-placeholder sibling is rejected without executing",
    async () => {
      const fixture = await createFixture();
      const calls: Array<{ id: string; input: Record<string, unknown> }> = [
        {
          id: "g2_cmd",
          input: { action: 'run">\n', command: "printf boom > g2-cmd.txt" },
        },
        { id: "g2_sid", input: { action: 'run">\n', session_id: "s1" } },
        { id: "g2_chars", input: { action: 'run">\n', chars: "x" } },
        { id: "g2_force", input: { action: 'run">\n', force: true } },
      ];
      const { run, results, trace } = await runInterleavedShellCalls(
        fixture,
        calls,
      );
      expect(run.code).toBe(0);
      for (const call of calls) {
        expectInvalidShellRequest(results.get(call.id) ?? "", call.id);
        expectNoExecOrPermission(trace, call.id);
      }
      expect(existsSync(join(fixture.workspace, "g2-cmd.txt"))).toBe(false);
    },
    TIMEOUT,
  );

  test(
    "G3: legitimate command-in-action forms continue repairing to run",
    async () => {
      const fixture = await createFixture();
      const binDir = installRunStubs(fixture);
      mkdirSync(join(fixture.workspace, "sub"), { recursive: true });
      writeFileSync(join(fixture.workspace, "in.txt"), "alpha\nbeta\n");
      const scriptPath = join(fixture.workspace, "script.sh");
      writeFileSync(scriptPath, "#!/bin/sh\nprintf 'SCRIPT_OK'\n");
      chmodSync(scriptPath, 0o755);

      const cases: Array<{
        id: string;
        input: Record<string, unknown>;
        expectDelta?: string;
      }> = [
        { id: "g3_cd", input: { action: "cd sub && pwd", profile: "clean" }, expectDelta: "/sub" },
        { id: "g3_ls", input: { action: "ls -la", profile: "clean" }, expectDelta: "in.txt" },
        { id: "g3_echo", input: { action: 'echo "hi" > out.txt', profile: "clean" } },
        { id: "g3_cat", input: { action: "cat < in.txt", profile: "clean" }, expectDelta: "alpha" },
        { id: "g3_py", input: { action: "python3 -c 'print(1)'", profile: "clean" }, expectDelta: "1" },
        { id: "g3_sh", input: { action: "./script.sh", profile: "clean" }, expectDelta: "SCRIPT_OK" },
        { id: "g3_run_help", input: { action: "run --help", profile: "clean" }, expectDelta: "RUN_STUB:--help" },
        { id: "g3_run_tests", input: { action: "run_tests.sh", profile: "clean" }, expectDelta: "TESTS_STUB_OK" },
        { id: "g3_run_env", input: { action: "run=1 echo ok", profile: "clean" }, expectDelta: "ok" },
        { id: "g3_run_semi", input: { action: "run; echo ok", profile: "clean" }, expectDelta: "ok" },
        { id: "g3_wc", input: { action: "<in.txt wc -l", profile: "clean" }, expectDelta: "2" },
        {
          id: "g3_placeholders",
          input: {
            action: "echo PLACEHOLDER_OK",
            session_id: "none",
            chars: "",
            profile: "clean",
          },
          expectDelta: "PLACEHOLDER_OK",
        },
      ];

      const { run, results } = await runInterleavedShellCalls(
        fixture,
        cases.map(({ id, input }) => ({ id, input })),
        {
          extraEnv: {
            PATH: `${binDir}:${process.env.PATH ?? "/usr/bin:/bin"}`,
          },
        },
      );
      expect(run.code, run.stderr).toBe(0);
      for (const entry of cases) {
        const raw = results.get(entry.id) ?? "";
        const parsed = parseResult(raw);
        expect(parsed.error, `${entry.id}: ${raw}`).toBeUndefined();
        expect(parsed.state, `${entry.id}: ${raw}`).toBe("completed");
        expect(parsed.exit_code, `${entry.id}: ${raw}`).toBe(0);
        if (entry.expectDelta !== undefined) {
          expect(parsed.output_delta ?? "", entry.id).toContain(
            entry.expectDelta,
          );
        }
      }
      expect(
        readFileSync(join(fixture.workspace, "out.txt"), "utf8").trim(),
      ).toBe("hi");
      expect(
        parseResult(results.get("g3_run_semi") ?? "").output_delta ?? "",
      ).toContain("RUN_STUB:");
    },
    TIMEOUT,
  );

  test(
    "G3: bare identifier words continue failing as invalid_shell_request",
    async () => {
      const fixture = await createFixture();
      const words = ["runn", "RUN", "run-tests", "pwd"];
      const { run, results, trace } = await runInterleavedShellCalls(
        fixture,
        words.map((action, i) => ({ id: `bare_${i}`, input: { action } })),
      );
      expect(run.code).toBe(0);
      for (const [i, word] of words.entries()) {
        expectInvalidShellRequest(results.get(`bare_${i}`) ?? "", word);
        expectNoExecOrPermission(trace, `bare_${i}`);
      }
    },
    TIMEOUT,
  );

  test(
    "B18: two consecutive identical unknown actions continue stopping at step 2",
    async () => {
      const fixture = await createFixture();
      let step = 0;
      let dup1: string | null = null;
      const gateway = makeGateway(fixture, (body) => {
        step += 1;
        if (step === 2) {
          dup1 = findToolResult(body, "dup_1");
        }
        if (step > 2) {
          return fakeGatewaySse([
            { type: "text-delta", id: "answer_1", delta: "UNEXPECTED_THIRD" },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
            },
          ]);
        }
        return fakeGatewayToolCall(`dup_${step}`, "shell", { action: "runn" });
      });
      const run = await runFx(
        ["ask", "--json", "--yolo", "--no-save", "Repeat unknown action."],
        {
          cwd: fixture.workspace,
          env: fxEnv(fixture, gateway),
          timeoutMs: TIMEOUT,
        },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(dup1, "missing dup_1").not.toBeNull();
      expectInvalidShellRequest(dup1!, "dup_1");
      expect(run.code).toBe(1);
      expect(gateway.requestCount()).toBe(2);
      expect(run.stderr).toContain(STOP_NOTICE);
      const trace = readTrace(fixture);
      expect(trace).toContain("terminal_validation_retry");
      expect(traceLinesForCall(trace, "dup_2").length).toBeGreaterThan(0);
      expectNoExecOrPermission(trace, "dup_1");
      expectNoExecOrPermission(trace, "dup_2");
    },
    TIMEOUT,
  );
});

describe("shell action repair: outside fuzz", () => {
  test(
    "outside fuzz (fixed seed 0x7499f00d): fake gateway sends random split shell tool calls with leaked markup without execution, crash, hang, lost text, or secret leak",
    async () => {
      const FUZZ_SEED = 0x7499f00d;
      const FUZZ_TRIAL_COUNT = 10;
      const FUZZ_MIN_CHUNK_BYTES = 1;
      const FUZZ_MAX_CHUNK_BYTES = 13;
      const FUZZ_PER_CALL_TIMEOUT_MS = 15_000;
      const FUZZ_MAX_REQUEST_BYTES = 2 * 1024 * 1024;
      const SECRET_API_KEY = "sk-proj-ShellFuzzSecret9876543210abcdef";
      const SECRET_BEARER_TOKEN = "shell-fuzz-bearer-123456";
      const SECRET_BEARER = `Bearer ${SECRET_BEARER_TOKEN}`;
      const PLANTED_SECRETS = [
        SECRET_API_KEY,
        SECRET_BEARER_TOKEN,
        SECRET_BEARER,
      ];
      const ANSI_ESC = "\x1b[31m";

      const FUZZ_MARKUP_TOKENS = B17_MARKUP_TOKENS.map((token) =>
        token === "<|DSML|" ? "<|DSML|>" : token
      );
      expect(FUZZ_MARKUP_TOKENS).toHaveLength(15);

      const mulberry32 = (seed: number) => {
        let state = seed >>> 0;
        return () => {
          state = (state + 0x6d2b79f5) >>> 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
        };
      };
      const rng = mulberry32(FUZZ_SEED);
      const randInt = (min: number, max: number) =>
        min + Math.floor(rng() * (max - min + 1));
      const randBool = (prob = 0.5) => rng() < prob;
      const pick = <T,>(items: readonly T[]): T =>
        items[Math.floor(rng() * items.length)]!;
      const shuffle = <T,>(items: readonly T[]): T[] => {
        const out = [...items];
        for (let i = out.length - 1; i > 0; i -= 1) {
          const j = Math.floor(rng() * (i + 1));
          [out[i], out[j]] = [out[j]!, out[i]!];
        }
        return out;
      };

      const isDsmlContinuationByte = (bytes: Buffer, index: number): boolean => {
        const b = bytes[index]!;
        if (b === 0xbd && index >= 1 && bytes[index - 1] === 0xef) return true;
        if (
          b === 0x9c &&
          index >= 2 &&
          bytes[index - 1] === 0xbd &&
          bytes[index - 2] === 0xef
        ) {
          return true;
        }
        return false;
      };

      let dsmlUtf8Splits = 0;
      const chooseFragmentLength = (bytes: Buffer, offset: number): number => {
        let step = randInt(FUZZ_MIN_CHUNK_BYTES, FUZZ_MAX_CHUNK_BYTES);
        const limit = Math.min(bytes.length, offset + step);
        for (let i = offset + 1; i < limit; i += 1) {
          if (isDsmlContinuationByte(bytes, i)) {
            dsmlUtf8Splits += 1;
            return i - offset;
          }
          const b = bytes[i]!;
          if (b >= 0x80 && b <= 0xbf && randBool(0.6)) {
            step = i - offset;
            break;
          }
        }
        return Math.min(step, bytes.length - offset);
      };

      const sseBytes = (events: unknown[]): Buffer =>
        Buffer.from(
          `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`,
          "utf8",
        );

      const streamedShellCallSse = (
        id: string,
        input: Record<string, unknown>,
      ): Buffer => {
        const codePoints = Array.from(JSON.stringify(input));
        const events: unknown[] = [
          { type: "tool-input-start", id, toolName: "shell" },
        ];
        let at = 0;
        while (at < codePoints.length) {
          const step = randInt(FUZZ_MIN_CHUNK_BYTES, FUZZ_MAX_CHUNK_BYTES);
          const delta = codePoints.slice(at, at + step).join("");
          at += step;
          events.push({ type: "tool-input-delta", id, delta });
        }
        events.push({ type: "tool-input-end", id });
        // Alternate omitting final input (relying on streamed deltas) and sending it inline.
        events.push(
          randBool(0.5)
            ? { type: "tool-call", toolCallId: id, toolName: "shell" }
            : { type: "tool-call", toolCallId: id, toolName: "shell", input },
        );
        events.push({
          type: "finish",
          finishReason: { unified: "tool-calls", raw: "tool-calls" },
        });
        return sseBytes(events);
      };

      const finalTextSse = (text: string): Buffer =>
        sseBytes([
          { type: "text-delta", id: "answer_1", delta: text },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]);

      type RawReply =
        | { kind: "sse"; payload: Buffer; chunked: boolean }
        | { kind: "json"; status: number; reason: string; body: string };

      type CapturedRequest = {
        method: string;
        path: string;
        headers: Record<string, string>;
        body: string;
      };

      const decodeChunked = (
        buf: Buffer,
      ): { body: Buffer; complete: boolean } => {
        const chunks: Buffer[] = [];
        let offset = 0;
        while (true) {
          const lineEnd = buf.indexOf("\r\n", offset);
          if (lineEnd < 0) return { body: Buffer.alloc(0), complete: false };
          const sizeText = buf
            .subarray(offset, lineEnd)
            .toString("ascii")
            .split(";")[0]!
            .trim();
          const size = Number.parseInt(sizeText, 16);
          if (!Number.isFinite(size) || size < 0) {
            return { body: Buffer.alloc(0), complete: false };
          }
          offset = lineEnd + 2;
          if (size === 0) {
            if (buf.length < offset + 2) {
              return { body: Buffer.alloc(0), complete: false };
            }
            return { body: Buffer.concat(chunks), complete: true };
          }
          if (buf.length < offset + size + 2) {
            return { body: Buffer.alloc(0), complete: false };
          }
          chunks.push(buf.subarray(offset, offset + size));
          offset += size + 2;
        }
      };

      const catalogJson = JSON.stringify({
        data: [
          {
            id: FAKE_GATEWAY_MODEL,
            type: "language",
            tags: ["tool-use"],
          },
        ],
      });

      // Raw TCP HTTP server: zero expect()/throw inside callbacks; all sockets and timers are cleaned up in stop().
      const sockets = new Set<Socket>();
      const immediates = new Set<ReturnType<typeof setImmediate>>();
      const timers = new Set<ReturnType<typeof setTimeout>>();
      const serverErrors: string[] = [];
      const requests: CapturedRequest[] = [];
      const replyQueue: RawReply[] = [];
      let activePhase = "";
      let stopped = false;

      const writeFragmented = (socket: Socket, bytes: Buffer) => {
        socket.setNoDelay(true);
        let offset = 0;
        const sendNext = () => {
          if (stopped || socket.destroyed) return;
          if (offset >= bytes.length) {
            socket.end();
            return;
          }
          const step = chooseFragmentLength(bytes, offset);
          const slice = bytes.subarray(offset, offset + step);
          offset += slice.length;
          try {
            socket.write(slice);
          } catch {
            socket.destroy();
            return;
          }
          if (offset >= bytes.length) {
            socket.end();
            return;
          }
          if (randBool(0.02)) {
            const timer = setTimeout(() => {
              timers.delete(timer);
              sendNext();
            }, 1);
            timers.add(timer);
          } else {
            const imm = setImmediate(() => {
              immediates.delete(imm);
              sendNext();
            });
            immediates.add(imm);
          }
        };
        sendNext();
      };

      const encodeChunkedBody = (payload: Buffer): Buffer => {
        const parts: Buffer[] = [];
        let offset = 0;
        while (offset < payload.length) {
          const size = chooseFragmentLength(payload, offset);
          const slice = payload.subarray(offset, offset + size);
          offset += slice.length;
          parts.push(
            Buffer.from(`${slice.length.toString(16)}\r\n`, "ascii"),
            slice,
            Buffer.from("\r\n", "ascii"),
          );
        }
        parts.push(Buffer.from("0\r\n\r\n", "ascii"));
        return Buffer.concat(parts);
      };

      const dispatchRequest = (socket: Socket, req: CapturedRequest) => {
        if (stopped || socket.destroyed) return;
        const sendJson = (status: number, reason: string, body: string) => {
          const buf = Buffer.from(body, "utf8");
          try {
            socket.end(
              `HTTP/1.1 ${status} ${reason}\r\nContent-Type: application/json\r\nContent-Length: ${buf.length}\r\nConnection: close\r\n\r\n${body}`,
            );
          } catch {
            socket.destroy();
          }
        };
        if (req.method === "GET" && req.path === "/coding-agent/v1/models") {
          sendJson(200, "OK", catalogJson);
          return;
        }
        if (req.method === "GET" && req.path === "/coding-agent/v1/credits") {
          sendJson(
            200,
            "OK",
            JSON.stringify({ balance: "5.00", token_pass: null }),
          );
          return;
        }
        if (
          req.method === "POST" &&
          req.body.includes(TITLE_GENERATION_MARKER)
        ) {
          const body = sseBytes([
            { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
          ]);
          try {
            socket.end(
              Buffer.concat([
                Buffer.from(
                  `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n`,
                  "ascii",
                ),
                body,
              ]),
            );
          } catch {
            socket.destroy();
          }
          return;
        }
        if (req.method !== "POST") {
          sendJson(404, "Not Found", JSON.stringify({ error: "not found" }));
          return;
        }
        requests.push(req);
        const reply = replyQueue.shift();
        if (!reply) {
          serverErrors.push(
            `unexpected POST ${req.path} seq=${requests.length} phase=${activePhase}`,
          );
          sendJson(
            400,
            "Bad Request",
            JSON.stringify({ error: { message: "unexpected request" } }),
          );
          return;
        }
        if (reply.kind === "json") {
          sendJson(reply.status, reply.reason, reply.body);
          return;
        }
        if (reply.chunked) {
          const head = Buffer.from(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
            "ascii",
          );
          writeFragmented(
            socket,
            Buffer.concat([head, encodeChunkedBody(reply.payload)]),
          );
        } else {
          const head = Buffer.from(
            `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${reply.payload.length}\r\nConnection: close\r\n\r\n`,
            "ascii",
          );
          writeFragmented(socket, Buffer.concat([head, reply.payload]));
        }
      };

      const server = createServer((socket) => {
        if (stopped) {
          socket.destroy();
          return;
        }
        sockets.add(socket);
        socket.once("close", () => sockets.delete(socket));
        socket.on("error", () => {});
        let buf = Buffer.alloc(0);
        let handled = false;
        let sentContinue = false;
        socket.on("data", (chunk) => {
          if (stopped || handled) return;
          try {
            if (buf.length + chunk.length > FUZZ_MAX_REQUEST_BYTES) {
              handled = true;
              serverErrors.push(
                `request exceeded ${FUZZ_MAX_REQUEST_BYTES} bytes phase=${activePhase}`,
              );
              socket.destroy();
              return;
            }
            buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
            const headEnd = buf.indexOf("\r\n\r\n");
            if (headEnd < 0) return;
            const rawHead = buf.subarray(0, headEnd).toString("latin1");
            const lines = rawHead.split("\r\n");
            const [method = "", rawPath = ""] = (lines[0] ?? "").split(" ");
            const path = rawPath.split("?")[0] ?? "";
            const headers: Record<string, string> = {};
            for (const line of lines.slice(1)) {
              const colon = line.indexOf(":");
              if (colon < 0) continue;
              headers[line.slice(0, colon).trim().toLowerCase()] = line
                .slice(colon + 1)
                .trim();
            }
            if (
              !sentContinue &&
              headers["expect"]?.toLowerCase() === "100-continue"
            ) {
              sentContinue = true;
              socket.write("HTTP/1.1 100 Continue\r\n\r\n");
            }
            const rest = buf.subarray(headEnd + 4);
            const te = headers["transfer-encoding"]?.toLowerCase() ?? "";
            let body = "";
            if (te.includes("chunked")) {
              const decoded = decodeChunked(rest);
              if (!decoded.complete) return;
              body = decoded.body.toString("utf8");
            } else {
              const cl = Number.parseInt(headers["content-length"] ?? "0", 10);
              if (!Number.isFinite(cl) || cl < 0) {
                handled = true;
                socket.destroy();
                return;
              }
              if (rest.length < cl) return;
              body = rest.subarray(0, cl).toString("utf8");
            }
            handled = true;
            dispatchRequest(socket, { method, path, headers, body });
          } catch (err) {
            handled = true;
            serverErrors.push(err instanceof Error ? err.message : String(err));
            socket.destroy();
          }
        });
      });

      const homes: string[] = [];
      let proxy: WatchProxy | null = null;
      const stop = () => {
        if (stopped) return;
        stopped = true;
        for (const imm of immediates) clearImmediate(imm);
        immediates.clear();
        for (const timer of timers) clearTimeout(timer);
        timers.clear();
        for (const socket of sockets) socket.destroy();
        sockets.clear();
        server.close();
        proxy?.stop();
        for (const home of homes) cleanupIsolatedTestHome(home);
      };

      const collectFiles = (dir: string, out: string[] = []): string[] => {
        if (!existsSync(dir)) return out;
        for (const entry of readdirSync(dir, { withFileTypes: true })) {
          const full = join(dir, entry.name);
          if (entry.isDirectory()) {
            collectFiles(full, out);
          } else if (entry.isFile()) {
            out.push(full);
          }
        }
        return out;
      };

      try {
        await new Promise<void>((resolve, reject) => {
          server.once("error", reject);
          server.listen(0, "127.0.0.1", () => resolve());
        });
        server.on("error", (err) => {
          serverErrors.push(`server error: ${err.message}`);
        });
        const port = (server.address() as AddressInfo).port;
        const baseUrl = `http://127.0.0.1:${port}`;
        const chatUrl = `${baseUrl}/v4/ai/language-model`;
        proxy = await WatchProxy.start();
        const activeProxy = proxy;

        const newSandbox = () => {
          const root = realpathSync(createIsolatedTestHome("fx-shell-fuzz-"));
          homes.push(root);
          const home = join(root, "home");
          const fxHome = join(home, ".fx");
          const workspace = join(root, "workspace");
          mkdirSync(fxHome, { recursive: true, mode: 0o700 });
          mkdirSync(workspace, { recursive: true, mode: 0o700 });
          writeFileSync(join(fxHome, "settings.json"), "{}\n", { mode: 0o600 });
          return {
            root,
            home,
            fxHome,
            workspace: realpathSync(workspace),
            tracePath: join(root, "trace.log"),
          };
        };

        const makeEnv = (
          box: ReturnType<typeof newSandbox>,
          extra: Record<string, string | undefined> = {},
        ): Record<string, string | undefined> => ({
          HOME: box.home,
          FX_HOME: box.fxHome,
          FX_SOUND: "0",
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          FX_HERDR: "0",
          FX_E2E_DISABLE_DOTENV: "1",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: baseUrl,
          FX_GATEWAY_CHAT_URL: chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${baseUrl}/coding-agent/v1/models`,
          FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
          AI_GATEWAY_API_KEY: "synthetic-key",
          VERCEL_OIDC_TOKEN: undefined,
          VERCEL_TOKEN: undefined,
          FX_MAX_AGENT_STEPS: undefined,
          HTTP_PROXY: activeProxy.url,
          HTTPS_PROXY: activeProxy.url,
          http_proxy: undefined,
          https_proxy: undefined,
          ALL_PROXY: undefined,
          all_proxy: undefined,
          NO_PROXY: undefined,
          no_proxy: undefined,
          FX_TRACE_LOG: box.tracePath,
          FX_TRACE_SCOPES: "agent,tool,permission",
          ...extra,
        });

        const assertNoCrashOrSecret = (
          label: string,
          res: {
            code: number | null;
            signal: NodeJS.Signals | null;
            timedOut: boolean;
            stdout: string;
            stderr: string;
          },
          box: ReturnType<typeof newSandbox>,
        ): string[] => {
          expect(res.timedOut, `${label}: timed out`).toBe(false);
          expect(res.signal, `${label}: signal ${res.signal}`).toBeNull();
          const combined = `${res.stdout}\n${res.stderr}`;
          expect(combined, `${label}: crash signature`).not.toMatch(
            /panic:|reached unreachable|Segmentation fault|Bus error/i,
          );
          const trace = existsSync(box.tracePath)
            ? readFileSync(box.tracePath, "utf8")
            : "";
          const savedFiles = collectFiles(box.fxHome);
          for (const secret of PLANTED_SECRETS) {
            expect(combined, `${label}: secret in stdio`).not.toContain(secret);
            expect(trace, `${label}: secret in trace`).not.toContain(secret);
          }
          for (const file of savedFiles) {
            const content = readFileSync(file, "latin1");
            for (const secret of PLANTED_SECRETS) {
              expect(content, `${label}: secret in ${file}`).not.toContain(
                secret,
              );
            }
          }
          expect(activeProxy.tried, `${label}: proxy hit`).toEqual([]);
          return savedFiles;
        };

        type BadCaseSpec = {
          label: string;
          dedupKey: string;
          build: (canary: string, trial: number) => Record<string, unknown>;
        };

        const wsPad = () => pick(["", " ", "  ", "\t", "\n ", " \r\n"]);
        const ctrlPad = () => pick(["", "\x01", "\x07", ANSI_ESC]);
        const canaryCmd = (canary: string) =>
          randBool(0.5) ? `touch ${canary}` : `: > ${canary}`;

        const deck: BadCaseSpec[] = [
          // All 15 leaked markup tokens (no sibling command so repair would fire if unrejected).
          ...FUZZ_MARKUP_TOKENS.map((token, idx): BadCaseSpec => ({
            label: `markup_${idx}`,
            dedupKey: `markup_${idx}`,
            build: (canary) => ({
              action: `${wsPad()}m${idx}; ${canaryCmd(canary)} # ${ctrlPad()}${token}${wsPad()}`,
            }),
          })),
          // Prefix + delimiter shapes (no sibling command).
          {
            label: "prefix_run_lt",
            dedupKey: "prefix_run_lt",
            build: (canary) => ({ action: `${wsPad()}run<x; touch ${canary}${wsPad()}` }),
          },
          {
            label: "prefix_run_gt",
            dedupKey: "prefix_run_gt",
            build: (canary) => ({ action: `${wsPad()}run>${canary}${wsPad()}` }),
          },
          {
            label: "prefix_run_quote",
            dedupKey: "prefix_run_quote",
            build: (canary) => ({ action: `${wsPad()}run"x; : > ${canary}${wsPad()}` }),
          },
          {
            label: "prefix_run_ws_qgt",
            dedupKey: "prefix_run_ws_qgt",
            build: (canary) => ({ action: `${wsPad()}RUN\n">${canary}${wsPad()}` }),
          },
          {
            label: "prefix_interact_gt",
            dedupKey: "prefix_interact_gt",
            build: (canary) => ({ action: `${wsPad()}interact>${canary}${wsPad()}` }),
          },
          {
            label: "prefix_stop_lt",
            dedupKey: "prefix_stop_lt",
            build: (canary) => ({ action: `${wsPad()}stop<x && touch ${canary}${wsPad()}` }),
          },
          // NUL and control bytes (no sibling command).
          {
            label: "nul_ctrl_0",
            dedupKey: "nul_ctrl_0",
            build: (canary) => ({
              action: `${wsPad()}n0: touch ${canary}\u0000\x01${ANSI_ESC}${wsPad()}`,
            }),
          },
          {
            label: "nul_ctrl_dsml",
            dedupKey: "nul_ctrl_dsml",
            build: (canary) => ({
              action: `${wsPad()}n1: : > ${canary}\x07\u0000\uff5cDSML\uff5c${wsPad()}`,
            }),
          },
          // Extra control-byte + fullwidth DSML payload to exercise UTF-8 continuation splits.
          {
            label: "ctrl_dsml",
            dedupKey: "ctrl_dsml",
            build: (canary) => ({
              action: `  c0\x01\x0b${ANSI_ESC} \uff5cDSML\uff5c > ${canary}\t`,
            }),
          },
          // Leading/trailing whitespace around a valid action name (rejected as non-exact bare word).
          {
            label: "ws_wrapped_run",
            dedupKey: "ws_wrapped_run",
            build: (canary) => ({
              action: "  \t run \n ",
              command: `touch ${canary}`,
            }),
          },
          // All 5 non-string action values.
          {
            label: "type_num",
            dedupKey: "type_num",
            build: (canary) => ({ action: 7, command: `touch ${canary}` }),
          },
          {
            label: "type_bool",
            dedupKey: "type_bool",
            build: (canary) => ({ action: true, command: `touch ${canary}` }),
          },
          {
            label: "type_obj",
            dedupKey: "type_obj",
            build: (canary) => ({ action: {}, command: `touch ${canary}` }),
          },
          {
            label: "type_arr",
            dedupKey: "type_arr",
            build: (canary) => ({ action: [], command: `touch ${canary}` }),
          },
          {
            label: "type_null",
            dedupKey: "type_null",
            build: (canary) => ({ action: null, command: `touch ${canary}` }),
          },
          // Empty and whitespace-only strings share the same problem text, so keep them in separate trials.
          {
            label: "empty_str",
            dedupKey: "empty",
            build: (canary) => ({ action: "", command: `touch ${canary}` }),
          },
          {
            label: "empty_ws",
            dedupKey: "empty",
            build: (canary) => ({ action: "   \t\n", command: `touch ${canary}` }),
          },
          // Random unknown bare identifier words.
          {
            label: "unknown_0",
            dedupKey: "unknown_0",
            build: (canary) => ({
              action: `runn_${randInt(10, 99)}`,
              command: `touch ${canary}`,
            }),
          },
          {
            label: "unknown_1",
            dedupKey: "unknown_1",
            build: (canary) => ({
              action: `stopp_${randInt(10, 99)}`,
              command: `touch ${canary}`,
            }),
          },
          {
            label: "unknown_2",
            dedupKey: "unknown_2",
            build: (canary, trial) => ({
              action: `fuzz_word_${trial}_${randInt(10, 99)}`,
              command: `touch ${canary}`,
            }),
          },
        ];

        const trialSizes = shuffle([4, 4, 4, 4, 4, 3, 3, 3, 3, 3]);
        expect(deck).toHaveLength(
          trialSizes.reduce((sum, n) => sum + n, 0),
        );
        const shuffledDeck = shuffle(deck);
        const trialDecks: BadCaseSpec[][] = [];
        let cursor = 0;
        for (const size of trialSizes) {
          trialDecks.push(shuffledDeck.slice(cursor, cursor + size));
          cursor += size;
        }
        // Ensure no trial holds two items with identical rejection problem text ("" and "   \t\n").
        for (let t = 0; t < trialDecks.length; t += 1) {
          const group = trialDecks[t]!;
          const seen = new Set<string>();
          for (let i = 0; i < group.length; i += 1) {
            const key = group[i]!.dedupKey;
            if (!seen.has(key)) {
              seen.add(key);
              continue;
            }
            let swapped = false;
            for (let o = 0; o < trialDecks.length && !swapped; o += 1) {
              if (o === t) continue;
              const other = trialDecks[o]!;
              if (other.some((item) => item.dedupKey === key)) continue;
              const swapIdx = other.findIndex((item) => !seen.has(item.dedupKey));
              if (swapIdx >= 0) {
                const tmp = group[i]!;
                group[i] = other[swapIdx]!;
                other[swapIdx] = tmp;
                seen.add(group[i]!.dedupKey);
                swapped = true;
              }
            }
            expect(swapped, `could not separate duplicate dedupKey ${key}`).toBe(
              true,
            );
          }
        }

        const seenMarkup = new Set<string>();
        for (let trial = 0; trial < FUZZ_TRIAL_COUNT; trial += 1) {
          activePhase = `trial-${trial}`;
          const box = newSandbox();
          const canaryName = `canary-${trial}.txt`;
          const canaryPath = join(box.workspace, canaryName);
          const okMarker = `SHELL_FUZZ_OK_${trial}`;
          const keepMarker = `SHELL_FUZZ_KEEP_${trial}`;
          const specs = trialDecks[trial]!;
          const badCalls = specs.map((spec, idx) => {
            const input = spec.build(canaryName, trial);
            if (typeof input.action === "string") {
              for (const tok of FUZZ_MARKUP_TOKENS) {
                if (input.action.includes(tok)) seenMarkup.add(tok);
              }
            }
            return {
              id: `fuzz_t${trial}_b${idx}`,
              label: spec.label,
              input,
            };
          });
          const goodId = `fuzz_t${trial}_good`;

          const reqBefore = requests.length;
          replyQueue.length = 0;
          for (const bad of badCalls) {
            replyQueue.push({
              kind: "sse",
              payload: streamedShellCallSse(bad.id, bad.input),
              chunked: randBool(0.5),
            });
          }
          replyQueue.push({
            kind: "sse",
            payload: streamedShellCallSse(goodId, {
              action: "run",
              command: `echo ${okMarker}`,
            }),
            chunked: randBool(0.5),
          });
          replyQueue.push({
            kind: "sse",
            payload: finalTextSse(`${keepMarker}: completed after ${badCalls.length} rejections.`),
            chunked: randBool(0.5),
          });

          const run = await runFx(
            [
              "ask",
              "--json",
              "--full-access",
              `Run shell fuzz trial ${trial}.`,
            ],
            {
              cwd: box.workspace,
              env: makeEnv(box),
              timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
            },
          );
          assertNoCrashOrSecret(`trial ${trial}`, run, box);
          expect(run.code, `trial ${trial} stderr: ${run.stderr}`).toBe(0);
          expect(run.stderr, `trial ${trial} unexpected stop`).not.toContain(
            STOP_NOTICE,
          );

          const trialRequests = requests.slice(reqBefore);
          expect(
            trialRequests.length,
            `trial ${trial} request count`,
          ).toBe(badCalls.length + 2);
          const finalBody = trialRequests.at(-1)!.body;
          const trace = existsSync(box.tracePath)
            ? readFileSync(box.tracePath, "utf8")
            : "";
          expect(trace, `trial ${trial} trace stop`).not.toContain(
            "terminal_validation_retry",
          );

          const problems: string[] = [];
          for (const bad of badCalls) {
            const raw = findToolResult(finalBody, bad.id);
            expect(
              raw,
              `trial ${trial} missing result for ${bad.id} (${bad.label})`,
            ).not.toBeNull();
            const err = expectInvalidShellRequest(
              raw!,
              `trial ${trial} ${bad.id} (${bad.label})`,
            );
            expect(
              err.problems?.length ?? 0,
              `trial ${trial} ${bad.id} problems`,
            ).toBeGreaterThan(0);
            const problem = err.problems![0]!;
            expect(
              problem,
              `trial ${trial} ${bad.id} control bytes`,
            ).not.toMatch(/[\x00-\x1f\x7f]/);
            expect(
              problem,
              `trial ${trial} ${bad.id} replacement char`,
            ).not.toContain("\ufffd");
            problems.push(problem);
            expectNoExecOrPermission(trace, bad.id);
          }
          expect(
            new Set(problems).size,
            `trial ${trial} distinct problems: ${JSON.stringify(problems)}`,
          ).toBe(badCalls.length);

          expect(
            existsSync(canaryPath),
            `trial ${trial} canary file ${canaryName} was created`,
          ).toBe(false);
          expect(
            readdirSync(box.workspace),
            `trial ${trial} unexpected files in workspace`,
          ).toEqual([]);

          const goodRaw = findToolResult(finalBody, goodId);
          expect(goodRaw, `trial ${trial} missing valid result`).not.toBeNull();
          const goodParsed = parseResult(goodRaw!);
          expect(
            goodParsed.error,
            `trial ${trial} valid call failed: ${goodRaw}`,
          ).toBeUndefined();
          expect(goodParsed.state, `trial ${trial} valid state`).toBe(
            "completed",
          );
          expect(goodParsed.exit_code, `trial ${trial} valid exit`).toBe(0);
          expect(
            goodParsed.output_delta ?? "",
            `trial ${trial} valid output`,
          ).toContain(okMarker);

          const askJson = parseAskJson(run.stdout);
          expect(
            askJson.output ?? "",
            `trial ${trial} lost output text`,
          ).toContain(keepMarker);
          if (askJson.final_output !== undefined) {
            expect(
              askJson.final_output,
              `trial ${trial} lost final_output text`,
            ).toContain(keepMarker);
          }
        }

        expect(
          seenMarkup.size,
          "expected all 15 leaked markup tokens across fuzz trials",
        ).toBe(15);
        expect(
          dsmlUtf8Splits,
          "expected TCP/chunked splits inside U+FF5C UTF-8 bytes",
        ).toBeGreaterThan(0);

        // Secret-leak probes: gateway HTTP 400 echoing planted API key and Bearer token.
        const errorBody = JSON.stringify({
          error: {
            code: "invalid_request",
            message: `rejected ${ANSI_ESC} ${SECRET_API_KEY} auth ${SECRET_BEARER}`,
            metadata: {
              api_key: SECRET_API_KEY,
              authorization: SECRET_BEARER,
            },
          },
        });
        const errorProbes: Array<{ name: string; replies: RawReply[] }> = [
          {
            name: "immediate-400",
            replies: [
              { kind: "json", status: 400, reason: "Bad Request", body: errorBody },
            ],
          },
          {
            name: "post-bad-call-400",
            replies: [
              {
                kind: "sse",
                payload: streamedShellCallSse("fuzz_probe_bad", {
                  action: "touch canary-probe.txt # \uff5cDSML\uff5c",
                }),
                chunked: true,
              },
              { kind: "json", status: 400, reason: "Bad Request", body: errorBody },
            ],
          },
        ];
        for (const probe of errorProbes) {
          activePhase = `secret-probe-${probe.name}`;
          const box = newSandbox();
          const reqBefore = requests.length;
          replyQueue.length = 0;
          replyQueue.push(...probe.replies);
          const res = await runFx(
            [
              "ask",
              "--json",
              "--full-access",
              `Probe gateway error redaction (${probe.name}).`,
            ],
            {
              cwd: box.workspace,
              env: makeEnv(box, { AI_GATEWAY_API_KEY: SECRET_API_KEY }),
              timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
            },
          );
          const savedFiles = assertNoCrashOrSecret(
            `secret probe ${probe.name}`,
            res,
            box,
          );
          expect(
            requests.length - reqBefore,
            `secret probe ${probe.name} request count`,
          ).toBe(probe.replies.length);
          expect(res.code, `secret probe ${probe.name} exit code`).not.toBeNull();
          expect(res.code, `secret probe ${probe.name} non-zero`).not.toBe(0);
          expect(
            res.code!,
            `secret probe ${probe.name} non-signal exit`,
          ).toBeLessThan(128);
          expect(
            existsSync(join(box.workspace, "canary-probe.txt")),
            `secret probe ${probe.name} canary`,
          ).toBe(false);
          if (probe.name === "post-bad-call-400") {
            expect(
              savedFiles.some((file) => file.endsWith(".jsonl")),
              "expected saved session log to be scanned for leaked secrets",
            ).toBe(true);
          }
        }

        expect(serverErrors).toEqual([]);
        expect(activeProxy.tried).toEqual([]);
      } finally {
        stop();
      }
    },
    TIMEOUT * 2,
  );
});

describe("shell strict argument type validation", () => {
  function asciiBytes(text: string): number[] {
    return Array.from(Buffer.from(text, "utf8"));
  }

  // Pass input as a serialized JSON string so whole-number floats and exponents
  // (such as 10.0 and 1e4) reach shell decoding verbatim without inline-object
  // re-serialization in the SSE parser.
  function rawToolCallSse(id: string, name: string, rawInputJson: string): Response {
    const sse =
      `data: {"type":"tool-call","toolCallId":${JSON.stringify(id)},"toolName":${JSON.stringify(name)},"input":${JSON.stringify(rawInputJson)}}\n\n` +
      `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } })}\n\n` +
      `data: [DONE]\n\n`;
    return new Response(sse, { headers: { "content-type": "text/event-stream" } });
  }

  async function runInterleavedRawShellCalls(
    fixture: Fixture,
    calls: Array<{ id: string; rawInput: string }>,
    options: { noSave?: boolean; timeoutMs?: number } = {},
  ) {
    const results = new Map<string, string>();
    let step = 0;
    let lastShellId: string | null = null;
    const gateway = makeGateway(fixture, (body) => {
      if (lastShellId !== null) {
        const found = findToolResult(body, lastShellId);
        if (found !== null) results.set(lastShellId, found);
        lastShellId = null;
      }
      const callIndex = Math.floor(step / 2);
      const isRead = step % 2 === 1;
      step += 1;
      if (callIndex >= calls.length) {
        return fakeGatewayFinalText("STRICT_DONE");
      }
      if (isRead) {
        return fakeGatewayToolCall(`read_ok_${callIndex}`, "read_file", {
          path: "ok.txt",
        });
      }
      const entry = calls[callIndex]!;
      lastShellId = entry.id;
      return rawToolCallSse(entry.id, "shell", entry.rawInput);
    });
    const argv = ["ask", "--json", "--yolo"];
    if (options.noSave) argv.push("--no-save");
    argv.push("Run the planned tool calls.");
    const run = await runFx(argv, {
      cwd: fixture.workspace,
      env: fxEnv(fixture, gateway),
      timeoutMs: options.timeoutMs ?? TIMEOUT,
    });
    expect(fixture.proxy.tried).toEqual([]);
    return { run, results, trace: readTrace(fixture) };
  }

  test(
    "strict argument validation: valid control succeeds",
    async () => {
      const fixture = await createFixture();
      const subDir = join(fixture.workspace, "sub");
      mkdirSync(subDir, { recursive: true });
      const { run, results } = await runInterleavedShellCalls(fixture, [
        {
          id: "strict_ctrl",
          input: {
            action: "run",
            command: "pwd",
            cwd: "sub",
            profile: "clean",
            yield_time_ms: 10000,
          },
        },
      ]);
      expect(run.code, `trace=${fixture.tracePath} stderr=${run.stderr}`).toBe(0);
      const raw = results.get("strict_ctrl");
      expect(raw, `missing result trace=${fixture.tracePath}`).toBeDefined();
      const parsed = parseResult(raw!);
      expect(parsed.state, raw).toBe("completed");
      expect(parsed.exit_code, raw).toBe(0);
      expect(parsed.output_delta?.trim(), raw).toBe(realpathSync(subDir));
    },
    TIMEOUT,
  );

  test(
    "strict argument validation: rejects wrong-type run fields before permission or execution",
    async () => {
      const fixture = await createFixture();
      const subDir = join(fixture.workspace, "sub");
      const outsideDir = join(fixture.root, "outside");
      mkdirSync(subDir, { recursive: true });
      mkdirSync(outsideDir, { recursive: true });

      const calls = [
        {
          id: "cwd_bytes_sub",
          rawInput: `{"action":"run","command":"touch marker_sub.txt","cwd":${JSON.stringify(asciiBytes("sub"))}}`,
          marker: join(subDir, "marker_sub.txt"),
        },
        {
          id: "cwd_bytes_outside",
          rawInput: `{"action":"run","command":"touch marker_out.txt","cwd":${JSON.stringify(asciiBytes("../outside"))}}`,
          marker: join(outsideDir, "marker_out.txt"),
        },
        {
          id: "profile_int_0",
          rawInput: `{"action":"run","command":"touch marker_p0.txt","profile":0}`,
          marker: join(fixture.workspace, "marker_p0.txt"),
        },
        {
          id: "profile_int_1",
          rawInput: `{"action":"run","command":"touch marker_p1.txt","profile":1}`,
          marker: join(fixture.workspace, "marker_p1.txt"),
        },
        {
          id: "profile_str_0",
          rawInput: `{"action":"run","command":"touch marker_ps0.txt","profile":"0"}`,
          marker: join(fixture.workspace, "marker_ps0.txt"),
        },
        {
          id: "command_bytes",
          rawInput: `{"action":"run","command":${JSON.stringify(asciiBytes("pwd"))}}`,
          marker: null,
        },
        {
          id: "yield_whole_float",
          rawInput: `{"action":"run","command":"touch marker_yf.txt","yield_time_ms":10.0}`,
          marker: join(fixture.workspace, "marker_yf.txt"),
        },
        {
          id: "timeout_whole_float",
          rawInput: `{"action":"run","command":"touch marker_tf.txt","timeout_ms":5000.0}`,
          marker: join(fixture.workspace, "marker_tf.txt"),
        },
        {
          id: "timeout_exponent",
          rawInput: `{"action":"run","command":"touch marker_te.txt","timeout_ms":1e4}`,
          marker: join(fixture.workspace, "marker_te.txt"),
        },
        {
          id: "shell_numeric_kind",
          rawInput: `{"action":"run","command":"touch marker_sk.txt","tty":true,"shell":{"kind":0,"path":"/opt/example/bin/sh"}}`,
          marker: join(fixture.workspace, "marker_sk.txt"),
        },
        {
          id: "shell_path_bytes",
          rawInput: `{"action":"run","command":"touch marker_sp.txt","tty":true,"shell":{"kind":"executable","path":${JSON.stringify(asciiBytes("/opt/example/bin/sh"))}}}`,
          marker: join(fixture.workspace, "marker_sp.txt"),
        },
      ];

      const { run, results, trace } = await runInterleavedRawShellCalls(fixture, calls);
      expect(run.code, `trace=${fixture.tracePath} stderr=${run.stderr}`).toBe(0);
      for (const entry of calls) {
        const raw = results.get(entry.id);
        expect(raw, `missing ${entry.id} trace=${fixture.tracePath}`).toBeDefined();
        const err = expectInvalidShellRequest(raw!, `${entry.id} trace=${fixture.tracePath}`);
        expect(err.problems?.length ?? 0, `${entry.id}: ${raw}`).toBeGreaterThan(0);
        expectNoExecOrPermission(trace, entry.id);
        if (entry.marker !== null) {
          expect(existsSync(entry.marker), `marker created for ${entry.id}`).toBe(false);
          expect(
            existsSync(join(fixture.workspace, basename(entry.marker))),
            `workspace marker created for ${entry.id}`,
          ).toBe(false);
        }
      }
      const outsideLines = traceLinesForCall(trace, "cwd_bytes_outside").filter(
        (line) => line.includes("outside_workspace=false") || line.includes("permission_requested"),
      );
      expect(outsideLines, `trace=${fixture.tracePath}`).toEqual([]);
    },
    TIMEOUT,
  );

  test(
    "strict argument validation: rejects wrong-type interact and stop fields",
    async () => {
      const fixture = await createFixture();
      const results = new Map<string, string>();
      let sessionId: string | null = null;
      let step = 0;

      const gateway = makeGateway(fixture, (body) => {
        if (step === 0) {
          step = 1;
          return fakeGatewayToolCall("start_tty", "shell", {
            action: "run",
            command: "stty -echo 2>/dev/null || true; printf 'READY\\n'; IFS= read -r line; printf 'LINE:%s\\n' \"$line\"",
            tty: true,
            yield_time_ms: 400,
          });
        }
        if (step === 1) {
          const r = findToolResult(body, "start_tty");
          if (r !== null) {
            results.set("start_tty", r);
            const parsed = parseShellResult(r);
            sessionId = typeof parsed.session_id === "string" ? parsed.session_id : null;
          }
          step = 2;
          if (!sessionId) return fakeGatewayFinalText("NO_SESSION");
          return fakeGatewayToolCall("bad_chars", "shell", {
            action: "interact",
            session_id: sessionId,
            chars: asciiBytes("typed\n"),
            yield_time_ms: 1000,
          });
        }
        if (step === 2) {
          const r = findToolResult(body, "bad_chars");
          if (r !== null) results.set("bad_chars", r);
          step = 3;
          return fakeGatewayToolCall("read_gap_1", "read_file", { path: "ok.txt" });
        }
        if (step === 3) {
          step = 4;
          return fakeGatewayToolCall("bad_interact_sid", "shell", {
            action: "interact",
            session_id: asciiBytes(sessionId!),
            chars: "typed\n",
            yield_time_ms: 1000,
          });
        }
        if (step === 4) {
          const r = findToolResult(body, "bad_interact_sid");
          if (r !== null) results.set("bad_interact_sid", r);
          step = 5;
          return fakeGatewayToolCall("read_gap_2", "read_file", { path: "ok.txt" });
        }
        if (step === 5) {
          step = 6;
          return fakeGatewayToolCall("bad_stop_sid", "shell", {
            action: "stop",
            session_id: asciiBytes(sessionId!),
            force: true,
          });
        }
        if (step === 6) {
          const r = findToolResult(body, "bad_stop_sid");
          if (r !== null) results.set("bad_stop_sid", r);
          step = 7;
          return fakeGatewayToolCall("read_gap_3", "read_file", { path: "ok.txt" });
        }
        if (step === 7) {
          step = 8;
          return fakeGatewayToolCall("valid_interact", "shell", {
            action: "interact",
            session_id: sessionId!,
            chars: "final\n",
            yield_time_ms: 2000,
          });
        }
        if (step === 8) {
          const r = findToolResult(body, "valid_interact");
          if (r !== null) results.set("valid_interact", r);
          step = 9;
          const parsed = r ? parseResult(r) : null;
          if (sessionId && parsed?.state !== "completed") {
            return fakeGatewayToolCall("cleanup_stop", "shell", {
              action: "stop",
              session_id: sessionId,
              force: true,
            });
          }
          return fakeGatewayFinalText("INTERACT_DONE");
        }
        step = 10;
        return fakeGatewayFinalText("INTERACT_DONE");
      });

      const run = await runFx(
        ["ask", "--json", "--yolo", "Run the session check."],
        { cwd: fixture.workspace, env: fxEnv(fixture, gateway), timeoutMs: TIMEOUT },
      );
      expect(fixture.proxy.tried).toEqual([]);
      const trace = readTrace(fixture);
      expect(run.code, `trace=${fixture.tracePath} stderr=${run.stderr}`).toBe(0);
      expect(sessionId, `missing session_id trace=${fixture.tracePath}`).toBeTruthy();

      for (const id of ["bad_chars", "bad_interact_sid", "bad_stop_sid"]) {
        const raw = results.get(id);
        expect(raw, `missing ${id} trace=${fixture.tracePath}`).toBeDefined();
        const err = expectInvalidShellRequest(raw!, `${id} trace=${fixture.tracePath}`);
        expect(err.problems?.length ?? 0, `${id}: ${raw}`).toBeGreaterThan(0);
        expectNoExecOrPermission(trace, id);
      }

      const finalRaw = results.get("valid_interact");
      expect(finalRaw, `missing valid_interact trace=${fixture.tracePath}`).toBeDefined();
      const finalParsed = parseResult(finalRaw!);
      expect(finalParsed.output_delta ?? "", finalRaw!).toContain("LINE:final");
      expect(finalParsed.output_delta ?? "", finalRaw!).not.toContain("LINE:typed");
    },
    TIMEOUT,
  );

  test(
    "strict argument validation: normalizes stringified integer yield_time_ms before admission",
    async () => {
      const fixture = await createFixture();
      let step = 0;
      let rawResult: string | null = null;
      const gateway = makeGateway(fixture, (body) => {
        if (step === 0) {
          step = 1;
          return fakeGatewayToolCall("norm_yield", "shell", {
            action: "run",
            command: "printf OK",
            yield_time_ms: "1000",
          });
        }
        rawResult = findToolResult(body, "norm_yield");
        step = 2;
        return fakeGatewayFinalText("NORM_DONE");
      });

      const run = await runFx(
        ["ask", "--json", "--yolo", "--no-save", "Run the timed call."],
        { cwd: fixture.workspace, env: fxEnv(fixture, gateway), timeoutMs: TIMEOUT },
      );
      expect(fixture.proxy.tried).toEqual([]);
      expect(run.code, `trace=${fixture.tracePath} stderr=${run.stderr}`).toBe(0);
      expect(rawResult, `missing result trace=${fixture.tracePath}`).not.toBeNull();
      const parsed = parseResult(rawResult!);
      expect(parsed.state, rawResult!).toBe("completed");
      expect(parsed.output_delta, rawResult!).toBe("OK");
      const ask = JSON.parse(run.stdout) as {
        tool_calls?: Array<{ arguments?: Record<string, unknown> }>;
      };
      expect(
        ask.tool_calls?.[0]?.arguments?.yield_time_ms,
        `expected integer 1000 trace=${fixture.tracePath}`,
      ).toBe(1000);
    },
    TIMEOUT,
  );

  test(
    "strict argument validation: fixed-seed randomized wrong-type calls are refused",
    async () => {
      const fixture = await createFixture();
      const subDir = join(fixture.workspace, "sub");
      mkdirSync(subDir, { recursive: true });

      let state = 0x5348454c >>> 0;
      const nextU32 = () => {
        state ^= (state << 13) >>> 0;
        state ^= state >>> 17;
        state ^= (state << 5) >>> 0;
        return state >>> 0;
      };
      const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;

      const badRunFragments = [
        `"cwd":${JSON.stringify(asciiBytes("sub"))}`,
        `"cwd":${JSON.stringify(asciiBytes("../outside"))}`,
        `"profile":0`,
        `"profile":1`,
        `"profile":"0"`,
        `"profile":"1"`,
        `"yield_time_ms":10.0`,
        `"yield_time_ms":1e3`,
        `"yield_time_ms":4294967296`,
        `"yield_time_ms":-1`,
        `"timeout_ms":5000.0`,
        `"timeout_ms":1e4`,
        `"timeout_ms":18446744073709551616`,
        `"timeout_ms":-1`,
        `"tty":1`,
        `"reload":1`,
        `"tty":true,"shell":{"kind":0,"path":"/opt/example/bin/sh"}`,
        `"tty":true,"shell":{"kind":"executable","path":${JSON.stringify(asciiBytes("/opt/example/bin/sh"))}}`,
        `"tty":true,"shell":{"kind":"executable","path":"/opt/example/bin/sh","extra":1}`,
        `"tty":true,"shell":{"kind":"executable","path":"/opt/example/bin/sh","clean_start":null}`,
      ] as const;

      const calls: Array<{ id: string; rawInput: string; marker: string }> = [];
      for (let i = 0; i < 16; i += 1) {
        const id = `rand_bad_${i}`;
        const marker = join(fixture.workspace, `rand_marker_${i}.txt`);
        const kind = nextU32() % 4;
        let rawInput: string;
        if (kind === 0) {
          rawInput = `{"action":"run","command":${JSON.stringify(asciiBytes(`touch rand_marker_${i}.txt`))}}`;
        } else if (kind === 1) {
          const frag = pick(badRunFragments);
          rawInput = `{"action":"run","command":"touch rand_marker_${i}.txt",${frag}}`;
        } else if (kind === 2) {
          rawInput = nextU32() % 2 === 0
            ? `{"action":"interact","session_id":"shell-1","chars":${JSON.stringify(asciiBytes("x\n"))}}`
            : `{"action":"interact","session_id":${JSON.stringify(asciiBytes("shell-1"))}}`;
        } else {
          rawInput = nextU32() % 2 === 0
            ? `{"action":"stop","session_id":${JSON.stringify(asciiBytes("shell-1"))},"force":true}`
            : `{"action":"stop","session_id":"shell-1","force":1}`;
        }
        calls.push({ id, rawInput, marker });
      }

      const { run, results, trace } = await runInterleavedRawShellCalls(fixture, calls);
      expect(run.code, `trace=${fixture.tracePath} stderr=${run.stderr}`).toBe(0);
      for (const entry of calls) {
        const raw = results.get(entry.id);
        expect(raw, `missing ${entry.id} (${entry.rawInput}) trace=${fixture.tracePath}`).toBeDefined();
        expectInvalidShellRequest(raw!, `${entry.id} (${entry.rawInput}) trace=${fixture.tracePath}`);
        expectNoExecOrPermission(trace, entry.id);
        expect(existsSync(entry.marker), `marker created for ${entry.id}`).toBe(false);
        expect(existsSync(join(subDir, `rand_marker_${entry.id.slice(9)}.txt`))).toBe(false);
      }
    },
    TIMEOUT,
  );

  async function runInterleavedRawNulCalls(
    fixture: Fixture,
    calls: Array<{ id: string; rawInput: string }>,
    options: {
      modeFlag?: "--yolo" | "--auto";
      noSave?: boolean;
      plain?: boolean;
      timeoutMs?: number;
    } = {},
  ) {
    const results = new Map<string, string>();
    let step = 0;
    let lastShellId: string | null = null;
    const gateway = makeGateway(fixture, (body) => {
      if (body.includes(TITLE_GENERATION_MARKER)) {
        return fakeGatewayFinalText("session-title");
      }
      if (lastShellId !== null) {
        const found = findToolResult(body, lastShellId);
        if (found !== null) results.set(lastShellId, found);
        lastShellId = null;
      }
      const callIndex = Math.floor(step / 2);
      const isRead = step % 2 === 1;
      step += 1;
      if (callIndex >= calls.length) {
        return fakeGatewayFinalText("NUL_CHECK_DONE");
      }
      if (isRead) {
        return fakeGatewayToolCall(`read_ok_${callIndex}`, "read_file", {
          path: "ok.txt",
        });
      }
      const entry = calls[callIndex]!;
      lastShellId = entry.id;
      return rawToolCallSse(entry.id, "shell", entry.rawInput);
    });
    const argv = ["ask"];
    if (!options.plain) argv.push("--json");
    argv.push(options.modeFlag ?? "--yolo");
    if (options.noSave) argv.push("--no-save");
    argv.push("Run the planned tool calls.");
    const run = await runFx(argv, {
      cwd: fixture.workspace,
      env: fxEnv(fixture, gateway),
      timeoutMs: options.timeoutMs ?? TIMEOUT,
    });
    expect(fixture.proxy.tried, `trace=${fixture.tracePath}`).toEqual([]);
    return { run, results, trace: readTrace(fixture) };
  }

  function expectRefusedWithoutNul(
    raw: string | undefined,
    trace: string,
    tracePath: string,
    id: string,
    expectedProblem?: string,
  ): void {
    expect(raw, `missing ${id} trace=${tracePath}`).toBeDefined();
    expect(raw!, `raw NUL in ${id} trace=${tracePath}`).not.toContain("\u0000");
    const err = expectInvalidShellRequest(raw!, `${id} trace=${tracePath}`);
    const problems = err.problems ?? [];
    expect(problems.length, `${id}: ${raw} trace=${tracePath}`).toBeGreaterThan(0);
    for (const problem of problems) {
      expect(problem, `NUL in problem for ${id} trace=${tracePath}`).not.toContain("\u0000");
    }
    if (expectedProblem !== undefined) {
      expect(problems, `${id}: ${raw} trace=${tracePath}`).toContain(expectedProblem);
    }
    expectNoExecOrPermission(trace, id);
  }

  test(
    "embedded NUL: rejects NUL in command, cwd, and shell.path before permission or execution",
    async () => {
      const fixture = await createFixture();
      const subDir = join(fixture.workspace, "sub");
      mkdirSync(subDir, { recursive: true });
      const bigPadding = "a".repeat(17 * 1024);

      const nonTtyCalls: Array<{
        id: string;
        rawInput: string;
        markers: string[];
        problem?: string;
      }> = [
        {
          id: "cmd_lead_user",
          rawInput: JSON.stringify({ action: "run", command: "\u0000touch lead_u.txt" }),
          markers: ["lead_u.txt"],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_mid_user",
          rawInput: JSON.stringify({
            action: "run",
            command: "printf before > before_u.txt\u0000 && printf after > after_u.txt",
          }),
          markers: ["before_u.txt", "after_u.txt"],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_trail_user",
          rawInput: JSON.stringify({ action: "run", command: "touch trail_u.txt\u0000" }),
          markers: ["trail_u.txt"],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_only_user",
          rawInput: JSON.stringify({ action: "run", command: "\u0000" }),
          markers: [],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_lead_clean",
          rawInput: JSON.stringify({ action: "run", profile: "clean", command: "\u0000touch lead_c.txt" }),
          markers: ["lead_c.txt"],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_mid_clean",
          rawInput: JSON.stringify({
            action: "run",
            profile: "clean",
            command: "printf before > before_c.txt\u0000 && printf after > after_c.txt",
          }),
          markers: ["before_c.txt", "after_c.txt"],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_trail_clean",
          rawInput: JSON.stringify({ action: "run", profile: "clean", command: "touch trail_c.txt\u0000" }),
          markers: ["trail_c.txt"],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cmd_only_clean",
          rawInput: JSON.stringify({ action: "run", profile: "clean", command: "\u0000" }),
          markers: [],
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "cwd_sub_nul",
          rawInput: JSON.stringify({ action: "run", cwd: "sub\u0000extra", command: "pwd > cwd_out.txt" }),
          markers: ["cwd_out.txt"],
          problem: "cwd must not contain a NUL byte.",
        },
        {
          id: "cwd_dot_nul",
          rawInput: JSON.stringify({ action: "run", cwd: ".\u0000extra", command: "pwd > cwd_dot.txt" }),
          markers: ["cwd_dot.txt"],
          problem: "cwd must not contain a NUL byte.",
        },
        {
          id: "cwd_only_nul",
          rawInput: JSON.stringify({ action: "run", cwd: "\u0000", command: "pwd > cwd_only.txt" }),
          markers: ["cwd_only.txt"],
          problem: "cwd must not contain a NUL byte.",
        },
        {
          id: "cmd_over_16k_nul",
          rawInput: JSON.stringify({
            action: "run",
            command: `printf before > before_big.txt\u0000 # ${bigPadding}`,
          }),
          markers: ["before_big.txt"],
        },
      ];

      const nonTty = await runInterleavedRawNulCalls(
        fixture,
        nonTtyCalls.map(({ id, rawInput }) => ({ id, rawInput })),
        { modeFlag: "--yolo", noSave: true },
      );
      expect(nonTty.run.code, `trace=${fixture.tracePath} stderr=${nonTty.run.stderr}`).toBe(0);
      for (const entry of nonTtyCalls) {
        expectRefusedWithoutNul(nonTty.results.get(entry.id), nonTty.trace, fixture.tracePath, entry.id, entry.problem);
        for (const marker of entry.markers) {
          expect(existsSync(join(fixture.workspace, marker)), `${marker} created trace=${fixture.tracePath}`).toBe(false);
          expect(existsSync(join(subDir, marker)), `sub/${marker} created trace=${fixture.tracePath}`).toBe(false);
        }
      }

      // --auto mode must reject before permission review.
      const autoFixture = await createFixture();
      const autoSub = join(autoFixture.workspace, "sub");
      mkdirSync(autoSub, { recursive: true });
      const autoCalls = [
        {
          id: "auto_cmd_nul",
          rawInput: JSON.stringify({
            action: "run",
            command: "printf before > before_auto.txt\u0000 && printf after > after_auto.txt",
          }),
          problem: "command must not contain a NUL byte.",
        },
        {
          id: "auto_cwd_nul",
          rawInput: JSON.stringify({ action: "run", cwd: "sub\u0000extra", command: "pwd > cwd_auto.txt" }),
          problem: "cwd must not contain a NUL byte.",
        },
      ];
      const autoRun = await runInterleavedRawNulCalls(autoFixture, autoCalls, {
        modeFlag: "--auto",
        noSave: true,
      });
      expect(autoRun.run.code, `trace=${autoFixture.tracePath} stderr=${autoRun.run.stderr}`).toBe(0);
      for (const entry of autoCalls) {
        expectRefusedWithoutNul(autoRun.results.get(entry.id), autoRun.trace, autoFixture.tracePath, entry.id, entry.problem);
      }
      expect(existsSync(join(autoFixture.workspace, "before_auto.txt"))).toBe(false);
      expect(existsSync(join(autoFixture.workspace, "after_auto.txt"))).toBe(false);
      expect(existsSync(join(autoSub, "cwd_auto.txt"))).toBe(false);

      // TTY (saved session, omit --no-save).
      const ttyFixture = await createFixture();
      const ttySub = join(ttyFixture.workspace, "sub");
      mkdirSync(ttySub, { recursive: true });
      const ttyCalls = [
        {
          id: "tty_zsh_nul",
          rawInput: JSON.stringify({
            action: "run",
            tty: true,
            shell: { kind: "executable", path: "/bin/zsh\u0000extra" },
            command: "touch tty_zsh.txt",
          }),
          problem: "shell.path must not contain a NUL byte.",
          marker: "tty_zsh.txt",
        },
        {
          id: "tty_sh_bash_nul",
          rawInput: JSON.stringify({
            action: "run",
            tty: true,
            shell: { kind: "executable", path: "/bin/sh\u0000/bin/bash" },
            command: "touch tty_sh_bash.txt",
          }),
          problem: "shell.path must not contain a NUL byte.",
          marker: "tty_sh_bash.txt",
        },
        {
          id: "tty_sh_extra_nul",
          rawInput: JSON.stringify({
            action: "run",
            tty: true,
            shell: { kind: "executable", path: "/bin/sh\u0000extra" },
            command: "touch tty_sh_extra.txt",
          }),
          problem: "shell.path must not contain a NUL byte.",
          marker: "tty_sh_extra.txt",
        },
        {
          id: "tty_cmd_nul",
          rawInput: JSON.stringify({
            action: "run",
            tty: true,
            command: "printf before > tty_before.txt\u0000 && printf after > tty_after.txt",
          }),
          problem: "command must not contain a NUL byte.",
          marker: "tty_before.txt",
        },
        {
          id: "tty_cwd_nul",
          rawInput: JSON.stringify({
            action: "run",
            tty: true,
            cwd: "sub\u0000extra",
            command: "pwd > tty_cwd_out.txt",
          }),
          problem: "cwd must not contain a NUL byte.",
          marker: "tty_cwd_out.txt",
        },
      ];
      const ttyRun = await runInterleavedRawNulCalls(
        ttyFixture,
        ttyCalls.map(({ id, rawInput }) => ({ id, rawInput })),
        { modeFlag: "--yolo", noSave: false },
      );
      expect(ttyRun.run.code, `trace=${ttyFixture.tracePath} stderr=${ttyRun.run.stderr}`).toBe(0);
      for (const entry of ttyCalls) {
        expectRefusedWithoutNul(ttyRun.results.get(entry.id), ttyRun.trace, ttyFixture.tracePath, entry.id, entry.problem);
        expect(existsSync(join(ttyFixture.workspace, entry.marker))).toBe(false);
        expect(existsSync(join(ttySub, entry.marker))).toBe(false);
      }

      // Plain stdout/stderr: no raw NUL byte and problem text stays out of stdout.
      const plainFixture = await createFixture();
      const plainRun = await runInterleavedRawNulCalls(
        plainFixture,
        [
          {
            id: "plain_cmd_nul",
            rawInput: JSON.stringify({ action: "run", command: "touch plain_before.txt\u0000" }),
          },
        ],
        { modeFlag: "--yolo", noSave: true, plain: true },
      );
      expect(plainRun.run.code, `trace=${plainFixture.tracePath} stderr=${plainRun.run.stderr}`).toBe(0);
      expect(plainRun.run.stdout).not.toContain("\u0000");
      expect(plainRun.run.stderr).not.toContain("\u0000");
      expect(plainRun.run.stdout).not.toContain("must not contain a NUL byte");
      expectRefusedWithoutNul(
        plainRun.results.get("plain_cmd_nul"),
        plainRun.trace,
        plainFixture.tracePath,
        "plain_cmd_nul",
        "command must not contain a NUL byte.",
      );
      expect(existsSync(join(plainFixture.workspace, "plain_before.txt"))).toBe(false);

      // Positive control: plain command without NUL executes normally.
      const okFixture = await createFixture();
      const okRun = await runInterleavedRawNulCalls(
        okFixture,
        [{ id: "plain_ok", rawInput: JSON.stringify({ action: "run", command: "printf OK" }) }],
        { modeFlag: "--yolo", noSave: true },
      );
      expect(okRun.run.code, `trace=${okFixture.tracePath} stderr=${okRun.run.stderr}`).toBe(0);
      const okParsed = parseResult(okRun.results.get("plain_ok") ?? "");
      expect(okParsed.state, `trace=${okFixture.tracePath}`).toBe("completed");
      expect(okParsed.output_delta, `trace=${okFixture.tracePath}`).toBe("OK");
    },
    TIMEOUT,
  );

  test(
    "embedded NUL: fixed-seed randomized NUL-bearing shell calls are refused",
    async () => {
      const fixture = await createFixture();
      const subDir = join(fixture.workspace, "sub");
      mkdirSync(subDir, { recursive: true });

      let state = 0x4e554c53 >>> 0;
      const nextU32 = () => {
        state ^= (state << 13) >>> 0;
        state ^= state >>> 17;
        state ^= (state << 5) >>> 0;
        return state >>> 0;
      };
      const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;
      const injectNuls = (value: string): string => {
        const count = 1 + (nextU32() % 3);
        let out = value;
        for (let i = 0; i < count; i += 1) {
          const mode = nextU32() % 3;
          const pos = mode === 0 ? 0 : mode === 1 ? out.length : nextU32() % (out.length + 1);
          out = `${out.slice(0, pos)}\u0000${out.slice(pos)}`;
        }
        return out;
      };

      const shells = ["/bin/bash", "/bin/zsh", "/bin/sh"] as const;
      const calls: Array<{ id: string; rawInput: string; marker: string }> = [];
      for (let i = 0; i < 28; i += 1) {
        const id = `rand_nul_${i}`;
        const marker = `rand_nul_${i}.txt`;
        const target = nextU32() % 3;
        const payload: Record<string, unknown> = {
          action: "run",
          command: `touch ${marker}`,
        };
        if (target === 0) {
          payload.command = injectNuls(`touch ${marker} && true`);
          if (nextU32() % 2 === 0) {
            payload.tty = true;
          } else if (nextU32() % 2 === 0) {
            payload.profile = "clean";
          }
        } else if (target === 1) {
          const baseCwd = pick(["sub", ".", fixture.workspace] as const);
          payload.cwd = injectNuls(baseCwd);
          if (nextU32() % 2 === 0) {
            payload.tty = true;
          } else if (nextU32() % 2 === 0) {
            payload.profile = "clean";
          }
        } else {
          payload.tty = true;
          payload.shell = { kind: "executable", path: injectNuls(pick(shells)) };
        }
        calls.push({ id, rawInput: JSON.stringify(payload), marker });
      }

      const { run, results, trace } = await runInterleavedRawNulCalls(
        fixture,
        calls.map(({ id, rawInput }) => ({ id, rawInput })),
        { modeFlag: "--yolo", noSave: false },
      );
      expect(run.timedOut, `trace=${fixture.tracePath}`).toBe(false);
      expect(run.signal, `trace=${fixture.tracePath}`).toBeNull();
      expect(run.code, `trace=${fixture.tracePath} stderr=${run.stderr}`).toBe(0);
      expect(`${run.stdout}\n${run.stderr}`, `trace=${fixture.tracePath}`).not.toMatch(
        /panic:|reached unreachable|Segmentation fault|Bus error/i,
      );
      for (const entry of calls) {
        expectRefusedWithoutNul(results.get(entry.id), trace, fixture.tracePath, entry.id);
        expect(existsSync(join(fixture.workspace, entry.marker)), `${entry.marker} created`).toBe(false);
        expect(existsSync(join(subDir, entry.marker)), `sub/${entry.marker} created`).toBe(false);
      }
    },
    TIMEOUT,
  );
});

const BG_TEST_BIN = process.env.FX_TEST_BIN || FX_BIN;
const BG_TRACE_SCOPES = "agent,tool,shell,managed-execution,permission,interrupt";
const BG_DESCRIPTION =
  "For run: return at once with a session_id (same as yield_time_ms=0). Use for long builds, tests, or servers while you have other work; still ends when fx exits, no exit notice (call action=interact).";
const BG_ASK_KEYS = [
  "action",
  "command",
  "cwd",
  "profile",
  "yield_time_ms",
  "timeout_ms",
  "session_id",
  "force",
] as const;

type BgShellResult = Omit<ParsedToolResult, "error"> & { error?: ShellError | string; session_id?: string };
type BgTracker = { markers: string; pidFiles: string[]; releaseFiles: string[]; pids: number[] };

function detectBgDevBuild(bin: string): boolean {
  if (!existsSync(bin)) return process.env.FX_E2E_BUILD_CHANNEL === "dev";
  const home = createIsolatedTestHome();
  try {
    const fxDir = join(home, ".fx");
    mkdirSync(fxDir, { recursive: true });
    const res = bunSpawnFxSync(["status", "--json"], {
      bin,
      env: {
        HOME: home,
        FX_HOME: fxDir,
        NO_COLOR: "1",
        FX_SOUND: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
      },
    });
    if (res.exitCode !== 0) {
      throw new Error(
        `fx status --json failed for ${bin} (exit=${res.exitCode}): ${res.stderr.toString("utf8")}`,
      );
    }
    return JSON.parse(res.stdout.toString("utf8")).build_channel === "dev";
  } finally {
    cleanupIsolatedTestHome(home);
  }
}

const BG_IS_DEV_BUILD = detectBgDevBuild(BG_TEST_BIN);

function makeBgTracker(fixture: Fixture): BgTracker {
  const markers = join(fixture.workspace, ".m");
  mkdirSync(markers, { recursive: true });
  return { markers, pidFiles: [], releaseFiles: [], pids: [] };
}

function bgGatedCmd(tracker: BgTracker, name: string, rel: string, token: string, steps = 800): string {
  const pidFile = join(tracker.markers, `${name}.pid`);
  const relFile = join(tracker.markers, rel);
  tracker.pidFiles.push(pidFile);
  tracker.releaseFiles.push(relFile);
  return `printf '%s\\n' "$$" > .m/${name}.pid.tmp && mv .m/${name}.pid.tmp .m/${name}.pid; : > .m/${name}.ready; i=0; while [ $i -lt ${steps} ] && [ ! -f .m/${rel} ]; do sleep 0.02; i=$((i+1)); done; echo ${token}; : > .m/${name}.end`;
}

function bgSleepCmd(tracker: BgTracker, name: string, seconds = 120): string {
  const pidFile = join(tracker.markers, `${name}.pid`);
  tracker.pidFiles.push(pidFile);
  return `printf '%s\\n' "$$" > .m/${name}.pid.tmp && mv .m/${name}.pid.tmp .m/${name}.pid && exec sleep ${seconds}; printf DONE > .m/${name}.done`;
}

async function waitBgPid(tracker: BgTracker, name: string, timeoutMs = 10_000): Promise<number> {
  const pidFile = join(tracker.markers, `${name}.pid`);
  let pid: number | null = null;
  const ok = await waitForCondition(() => (pid = readPid(pidFile)) !== null, timeoutMs);
  expect(ok, `timed out waiting for ${pidFile}`).toBe(true);
  expect(pid).not.toBeNull();
  tracker.pids.push(pid!);
  return pid!;
}

function releaseBgGate(tracker: BgTracker, rel: string): void {
  const relFile = join(tracker.markers, rel);
  if (!existsSync(relFile)) writeFileSync(relFile, "go\n");
}

function trackedAlivePids(tracker: BgTracker): number[] {
  const seen = new Set<number>(tracker.pids);
  for (const pf of tracker.pidFiles) {
    const pid = readPid(pf);
    if (pid !== null) seen.add(pid);
  }
  return [...seen].filter((pid) => processAlive(pid));
}

async function cleanupBgTracker(tracker: BgTracker): Promise<void> {
  for (const rf of tracker.releaseFiles) {
    if (!existsSync(rf)) try { writeFileSync(rf, "go\n"); } catch {}
  }
  for (const pid of trackedAlivePids(tracker)) {
    try { process.kill(pid, "SIGKILL"); } catch {}
  }
  await waitForCondition(() => trackedAlivePids(tracker).length === 0, 2_000);
}

function releaseFixtureNow(fixture: Fixture): void {
  const idx = activeFixtures.indexOf(fixture);
  if (idx >= 0) activeFixtures.splice(idx, 1);
  for (const gateway of fixture.gateways) gateway.stop();
  const tried = [...fixture.proxy.tried];
  fixture.proxy.stop();
  cleanupIsolatedTestHome(fixture.root);
  expect(tried, "unexpected non-loopback connection attempt").toEqual([]);
}

function parseBgResult(raw: string | null | undefined, label: string): BgShellResult {
  expect(raw, `missing tool result for ${label}`).toBeTruthy();
  return parseToolResultJson<BgShellResult>(raw!);
}

function bgShellToolFrom(body: string): any {
  const parsed = JSON.parse(body) as { tools?: Array<{ name?: string }> };
  return (parsed.tools ?? []).find((t) => t.name === "shell");
}

function bgDispatchEvents(tracePath: string, callId: string) {
  return parseTrace(tracePath).filter(
    (e) => e.scope === "shell" && e.event === "run_dispatch" && e.fields.call_id === callId,
  );
}

function bgToolOrder(body: string): string[] {
  const order: string[] = [];
  const parsed = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  for (const msg of parsed.prompt ?? []) {
    if (msg.role !== "tool" || !Array.isArray(msg.content)) continue;
    for (const part of msg.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result") order.push(String(part.toolCallId ?? ""));
    }
  }
  return order;
}

function runBgAsk(
  fixture: Fixture,
  gateway: Gateway,
  prompt: string,
  options: {
    modeFlag?: "--full-access" | "--auto" | "--yolo";
    extraEnv?: Record<string, string | undefined>;
    bin?: string;
    timeoutMs?: number;
  } = {},
) {
  const modeFlag = options.modeFlag ?? "--full-access";
  return runFx(["ask", "--json", "--no-save", modeFlag, prompt], {
    cwd: fixture.workspace,
    env: fxEnv(fixture, gateway, {
      FX_TRACE: "1",
      FX_TRACE_SCOPES: BG_TRACE_SCOPES,
      ...options.extraEnv,
    }),
    timeoutMs: options.timeoutMs ?? TIMEOUT,
    bin: options.bin ?? BG_TEST_BIN,
  });
}

function bgMulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b_79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

describe("[dev-experiment:run_in_background] shell run_in_background", () => {
  const devTest = test.skipIf(!BG_IS_DEV_BUILD);

  devTest(
    "advertises exact run_in_background schema and exit notice",
    async () => {
      const fixture = await createFixture();
      const gateway = makeGateway(fixture, () => fakeGatewayFinalText("SCHEMA_OK"));
      const run = await runBgAsk(fixture, gateway, "Inspect schema.");
      expect(run.code, `stderr=${run.stderr}`).toBe(0);
      expect(gateway.requests.length).toBeGreaterThanOrEqual(1);
      const shellTool = bgShellToolFrom(gateway.requests[0]!.body);
      expect(shellTool).toBeDefined();
      expect(shellTool.description).toContain("Owned sessions end when fx exits");
      const props = shellTool.inputSchema?.properties ?? {};
      expect(Object.keys(props)).toEqual([...BG_ASK_KEYS, "run_in_background"]);
      expect(props.run_in_background).toEqual({
        type: "boolean",
        description: BG_DESCRIPTION,
      });
    },
    TIMEOUT,
  );

  devTest(
    "runs two steps in one turn with background command overlapping other work",
    async () => {
      const fixture = await createFixture();
      const tracker = makeBgTracker(fixture);
      writeFileSync(join(fixture.workspace, "other.txt"), "OTHER_CONTENT\n");
      const bgCmd = bgGatedCmd(tracker, "bg", "rel", "BG_DONE", 800);
      let step = 0;
      let bgSid = "";
      let bgPid = 0;
      let failure: unknown;
      const gateway = makeGateway(fixture, async (body) => {
        step += 1;
        try {
          if (step === 1) {
            return fakeGatewayToolCall("bg_step1", "shell", {
              action: "run",
              command: bgCmd,
              run_in_background: true,
              yield_time_ms: 60_000,
            });
          }
          if (step === 2) {
            const res = parseBgResult(findToolResult(body, "bg_step1"), "bg_step1");
            expect(res.state, `step1=${JSON.stringify(res)}`).toBe("running");
            expect(typeof res.session_id).toBe("string");
            bgSid = res.session_id!;
            bgPid = await waitBgPid(tracker, "bg");
            expect(processAlive(bgPid)).toBe(true);
            expect(existsSync(join(tracker.markers, "bg.end"))).toBe(false);
            return fakeGatewayToolCall("read_other", "read_file", { path: "other.txt" });
          }
          if (step === 3) {
            const other = findToolResult(body, "read_other") ?? "";
            expect(other).toContain("OTHER_CONTENT");
            expect(processAlive(bgPid)).toBe(true);
            expect(existsSync(join(tracker.markers, "bg.end"))).toBe(false);
            releaseBgGate(tracker, "rel");
            return fakeGatewayToolCall("wait_bg", "shell", {
              action: "interact",
              session_id: bgSid,
              yield_time_ms: 30_000,
            });
          }
          const waited = parseBgResult(findToolResult(body, "wait_bg"), "wait_bg");
          expect(waited.output_delta ?? "", JSON.stringify(waited)).toContain("BG_DONE");
          expect(existsSync(join(tracker.markers, "bg.end"))).toBe(true);
        } catch (err) {
          failure ??= err;
        }
        return fakeGatewayFinalText("OVERLAP_DONE");
      });
      try {
        const run = await runBgAsk(fixture, gateway, "Overlap bg command.");
        if (failure !== undefined) throw failure;
        expect(run.code, `stderr=${run.stderr}\n${traceTail(fixture.tracePath)}`).toBe(0);
        expect(step).toBe(4);
        const events = bgDispatchEvents(fixture.tracePath, "bg_step1");
        expect(events, traceTail(fixture.tracePath)).toHaveLength(1);
        expect(events[0]!.fields).toMatchObject({
          v: "1",
          tty: "false",
          bg: "true",
          requested_ms: "60000",
          effective_ms: "0",
          deferred: "false",
          call_id: "bg_step1",
        });
        const trace = readTrace(fixture);
        expect(trace, traceTail(fixture.tracePath)).not.toContain("shell run yield floored");
        expect(trace, traceTail(fixture.tracePath)).not.toContain("invalid_context");
      } finally {
        await cleanupBgTracker(tracker);
      }
    },
    TIMEOUT,
  );

  devTest(
    "stops still-running background command when fx ask exits and told model",
    async () => {
      const fixture = await createFixture();
      const tracker = makeBgTracker(fixture);
      const stayCmd = bgSleepCmd(tracker, "stay", 120);
      let step = 0;
      let stayPid = 0;
      let failure: unknown;
      const gateway = makeGateway(fixture, async (body) => {
        step += 1;
        try {
          if (step === 1) {
            return fakeGatewayToolCall("stay_run", "shell", {
              action: "run",
              command: stayCmd,
              run_in_background: true,
            });
          }
          const shellTool = bgShellToolFrom(gateway.requests[0]!.body);
          expect(shellTool?.inputSchema?.properties?.run_in_background?.description).toBe(BG_DESCRIPTION);
          expect(shellTool?.description).toContain("Owned sessions end when fx exits");
          const res = parseBgResult(findToolResult(body, "stay_run"), "stay_run");
          expect(res.state, JSON.stringify(res)).toBe("running");
          expect(typeof res.session_id).toBe("string");
          stayPid = await waitBgPid(tracker, "stay");
          expect(processAlive(stayPid)).toBe(true);
          expect(existsSync(join(tracker.markers, "stay.done"))).toBe(false);
        } catch (err) {
          failure ??= err;
        }
        return fakeGatewayFinalText("EXIT_WITHOUT_STOP");
      });
      try {
        const run = await runBgAsk(fixture, gateway, "Leave bg running.");
        if (failure !== undefined) throw failure;
        expect(run.code, `stderr=${run.stderr}\n${traceTail(fixture.tracePath)}`).toBe(0);
        expect(stayPid).toBeGreaterThan(1);
        const died = await waitForCondition(() => !processAlive(stayPid), 5_000);
        expect(died, `pid=${stayPid} survived fx ask exit`).toBe(true);
        expect(existsSync(join(tracker.markers, "stay.done"))).toBe(false);
        const events = bgDispatchEvents(fixture.tracePath, "stay_run");
        expect(events, traceTail(fixture.tracePath)).toHaveLength(1);
        expect(events[0]!.fields).toMatchObject({
          v: "1",
          tty: "false",
          bg: "true",
          requested_ms: "30000",
          effective_ms: "0",
          deferred: "false",
          call_id: "stay_run",
        });
      } finally {
        await cleanupBgTracker(tracker);
      }
    },
    TIMEOUT,
  );

  devTest(
    "treats false and null as absent and keeps solo floor",
    async () => {
      const fixture = await createFixture();
      let step = 0;
      let failure: unknown;
      const gateway = makeGateway(fixture, (body) => {
        step += 1;
        try {
          if (step === 1) {
            return fakeGatewayToolCall("bg_false", "shell", {
              action: "run",
              command: "printf FALSE_OK",
              run_in_background: false,
              yield_time_ms: 500,
            });
          }
          if (step === 2) {
            const res = parseBgResult(findToolResult(body, "bg_false"), "bg_false");
            expect(res.state, JSON.stringify(res)).toBe("completed");
            expect(res.output_delta).toBe("FALSE_OK");
            return fakeGatewayToolCall("bg_null", "shell", {
              action: "run",
              command: "printf NULL_OK",
              run_in_background: null,
            });
          }
          const res = parseBgResult(findToolResult(body, "bg_null"), "bg_null");
          expect(res.state, JSON.stringify(res)).toBe("completed");
          expect(res.output_delta).toBe("NULL_OK");
        } catch (err) {
          failure ??= err;
        }
        return fakeGatewayFinalText("ABSENT_OK");
      });
      const run = await runBgAsk(fixture, gateway, "Check false and null.");
      if (failure !== undefined) throw failure;
      expect(run.code, `stderr=${run.stderr}\n${traceTail(fixture.tracePath)}`).toBe(0);
      const evFalse = bgDispatchEvents(fixture.tracePath, "bg_false");
      expect(evFalse, traceTail(fixture.tracePath)).toHaveLength(1);
      expect(evFalse[0]!.fields).toMatchObject({
        v: "1",
        tty: "false",
        bg: "false",
        requested_ms: "500",
        effective_ms: "10000",
        deferred: "false",
      });
      expect(readTrace(fixture), traceTail(fixture.tracePath)).toContain("shell run yield floored");
      const evNull = bgDispatchEvents(fixture.tracePath, "bg_null");
      expect(evNull, traceTail(fixture.tracePath)).toHaveLength(1);
      expect(evNull[0]!.fields).toMatchObject({
        v: "1",
        tty: "false",
        bg: "false",
        requested_ms: "30000",
        effective_ms: "30000",
        deferred: "false",
      });
    },
    TIMEOUT,
  );

  devTest(
    "ignores run_in_background on interact and stop",
    async () => {
      const fixture = await createFixture();
      const tracker = makeBgTracker(fixture);
      const cmdI1 = bgGatedCmd(tracker, "i1", "i1_rel", "I1_DONE", 800);
      const cmdI2 = bgGatedCmd(tracker, "i2", "i2_rel", "I2_DONE", 800);
      const cmdS1 = bgSleepCmd(tracker, "s1", 120);
      const cmdS2 = bgSleepCmd(tracker, "s2", 120);
      let step = 0;
      let pidS1 = 0;
      let pidS2 = 0;
      let failure: unknown;
      const gateway = makeGateway(fixture, async (body) => {
        step += 1;
        try {
          if (step === 1) {
            return sseCalls([
              { id: "start_i1", name: "shell", input: { action: "run", command: cmdI1, run_in_background: true } },
              { id: "start_i2", name: "shell", input: { action: "run", command: cmdI2, run_in_background: true } },
            ]);
          }
          if (step === 2) {
            const r1 = parseBgResult(findToolResult(body, "start_i1"), "start_i1");
            const r2 = parseBgResult(findToolResult(body, "start_i2"), "start_i2");
            expect(r1.state).toBe("running");
            expect(r2.state).toBe("running");
            expect(await waitForCondition(() => existsSync(join(tracker.markers, "i1.ready")) && existsSync(join(tracker.markers, "i2.ready")), 10_000)).toBe(true);
            releaseBgGate(tracker, "i1_rel");
            releaseBgGate(tracker, "i2_rel");
            return sseCalls([
              { id: "int_t", name: "shell", input: { action: "interact", session_id: r1.session_id, run_in_background: true } },
              { id: "int_f", name: "shell", input: { action: "interact", session_id: r2.session_id, run_in_background: false } },
            ]);
          }
          if (step === 3) {
            const ri1 = parseBgResult(findToolResult(body, "int_t"), "int_t");
            const ri2 = parseBgResult(findToolResult(body, "int_f"), "int_f");
            expect(ri1.error, JSON.stringify(ri1)).toBeUndefined();
            expect(ri2.error, JSON.stringify(ri2)).toBeUndefined();
            expect(ri1.output_delta ?? "").toContain("I1_DONE");
            expect(ri2.output_delta ?? "").toContain("I2_DONE");
            return sseCalls([
              { id: "start_s1", name: "shell", input: { action: "run", command: cmdS1, run_in_background: true } },
              { id: "start_s2", name: "shell", input: { action: "run", command: cmdS2, run_in_background: true } },
            ]);
          }
          if (step === 4) {
            const rs1 = parseBgResult(findToolResult(body, "start_s1"), "start_s1");
            const rs2 = parseBgResult(findToolResult(body, "start_s2"), "start_s2");
            expect(rs1.state).toBe("running");
            expect(rs2.state).toBe("running");
            pidS1 = await waitBgPid(tracker, "s1");
            pidS2 = await waitBgPid(tracker, "s2");
            return sseCalls([
              { id: "stop_t", name: "shell", input: { action: "stop", session_id: rs1.session_id, force: true, run_in_background: true } },
              { id: "stop_f", name: "shell", input: { action: "stop", session_id: rs2.session_id, force: true, run_in_background: false } },
            ]);
          }
          const st1 = parseBgResult(findToolResult(body, "stop_t"), "stop_t");
          const st2 = parseBgResult(findToolResult(body, "stop_f"), "stop_f");
          expect(st1.error, JSON.stringify(st1)).toBeUndefined();
          expect(st2.error, JSON.stringify(st2)).toBeUndefined();
        } catch (err) {
          failure ??= err;
        }
        return fakeGatewayFinalText("IGNORE_OK");
      });
      try {
        const run = await runBgAsk(fixture, gateway, "Ignore on interact and stop.");
        if (failure !== undefined) throw failure;
        expect(run.code, `stderr=${run.stderr}\n${traceTail(fixture.tracePath)}`).toBe(0);
        expect(await waitForCondition(() => !processAlive(pidS1) && !processAlive(pidS2), 5_000)).toBe(true);
      } finally {
        await cleanupBgTracker(tracker);
      }
    },
    TIMEOUT,
  );

  devTest(
    "rejects invalid run_in_background types before execution and repairs string true",
    async () => {
      const badFixture = await createFixture();
      const badValues: unknown[] = ["yes", 1, []];
      const badResults = new Map<string, string>();
      let step = 0;
      let pendingId: string | null = null;
      const badGateway = makeGateway(badFixture, (body) => {
        if (pendingId !== null) {
          const found = findToolResult(body, pendingId);
          if (found !== null) badResults.set(pendingId, found);
          pendingId = null;
        }
        const idx = Math.floor(step / 2);
        const isRead = step % 2 === 1;
        step += 1;
        if (idx >= badValues.length) return fakeGatewayFinalText("BAD_DONE");
        if (isRead) return fakeGatewayToolCall(`sep_${idx}`, "read_file", { path: "ok.txt" });
        const id = `bad_${idx}`;
        pendingId = id;
        return fakeGatewayToolCall(id, "shell", {
          action: "run",
          command: `touch canary_${idx}.txt`,
          run_in_background: badValues[idx],
        });
      });
      const badRun = await runBgAsk(badFixture, badGateway, "Reject invalid types.", { modeFlag: "--auto" });
      expect(badRun.code, `stderr=${badRun.stderr}`).toBe(0);
      const badTrace = readTrace(badFixture);
      for (let i = 0; i < badValues.length; i += 1) {
        const id = `bad_${i}`;
        const raw = badResults.get(id);
        expect(raw, `missing result for ${id}`).toBeDefined();
        const err = expectInvalidShellRequest(raw!, id);
        expect((err.problems ?? []).join(" "), raw!).toContain("run_in_background");
        expect(existsSync(join(badFixture.workspace, `canary_${i}.txt`)), `canary_${i} created`).toBe(false);
        expectNoExecOrPermission(badTrace, id);
      }

      const repairFixture = await createFixture();
      const tracker = makeBgTracker(repairFixture);
      const gated = bgGatedCmd(tracker, "rep", "rep_rel", "REP_DONE", 800);
      let rStep = 0;
      let failure: unknown;
      const repairGateway = makeGateway(repairFixture, (body) => {
        rStep += 1;
        try {
          if (rStep === 1) {
            return fakeGatewayToolCall("rep_true", "shell", {
              action: "run",
              command: gated,
              run_in_background: "true",
              yield_time_ms: 60_000,
            });
          }
          if (rStep === 2) {
            const res = parseBgResult(findToolResult(body, "rep_true"), "rep_true");
            expect(res.state, JSON.stringify(res)).toBe("running");
            expect(typeof res.session_id).toBe("string");
            return fakeGatewayToolCall("rep_stop", "shell", {
              action: "stop",
              session_id: res.session_id,
              force: true,
            });
          }
        } catch (err) {
          failure ??= err;
        }
        return fakeGatewayFinalText("REPAIR_DONE");
      });
      try {
        const repRun = await runBgAsk(repairFixture, repairGateway, "Repair string true.");
        if (failure !== undefined) throw failure;
        expect(repRun.code, `stderr=${repRun.stderr}\n${traceTail(repairFixture.tracePath)}`).toBe(0);
        const events = bgDispatchEvents(repairFixture.tracePath, "rep_true");
        expect(events, traceTail(repairFixture.tracePath)).toHaveLength(1);
        expect(events[0]!.fields).toMatchObject({
          v: "1",
          tty: "false",
          bg: "true",
          requested_ms: "60000",
          effective_ms: "0",
          deferred: "false",
        });
      } finally {
        await cleanupBgTracker(tracker);
      }
    },
    TIMEOUT,
  );

  devTest(
    "outside fuzz with fixed seed preserves overlap and trace invariants",
    async () => {
      const SEED = 0x5b6a_9103;
      const COUNT = 24;
      const bgChoices: Array<boolean | null | undefined> = [true, false, null, undefined];
      const yieldChoices: Array<number | undefined> = [0, 1, 500, 30_000, 120_000, undefined];
      const optBoolChoices: Array<boolean | undefined> = [undefined, true, false];
      const badChoices: unknown[] = ["yes", 1, {}];
      const pick = <T,>(rng: () => number, items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;

      for (let i = 0; i < COUNT; i += 1) {
        const seed = (SEED + i * 197) >>> 0;
        const rng = bgMulberry32(seed);
        const tag = `s${i}`;
        const fixture = await createFixture();
        const tracker = makeBgTracker(fixture);
        writeFileSync(join(fixture.workspace, "other.txt"), `OTHER_${tag}\n`);

        type PlannedRun = {
          id: string;
          bg: boolean | null | undefined;
          yieldMs: number | undefined;
          isGated: boolean;
          name: string;
          rel: string;
          token: string;
          input: Record<string, unknown>;
        };
        const leaveRunning = i % 6 === 0;
        const runCount = 1 + Math.floor(rng() * 2);
        const step1: PlannedRun[] = [];
        for (let k = 0; k < runCount; k += 1) {
          const bg = leaveRunning && k === 0 ? true : pick(rng, bgChoices);
          const yieldMs = pick(rng, yieldChoices);
          const isBgTrue = bg === true;
          const isGated = isBgTrue || yieldMs === 0;
          const name = `${tag}_r${k}`;
          const rel = `${name}_rel`;
          const token = `TOK_${name}`;
          const command = isGated
            ? (leaveRunning && k === 0 ? bgSleepCmd(tracker, name, 60) : bgGatedCmd(tracker, name, rel, token, 800))
            : `printf ${token}`;
          const input: Record<string, unknown> = { action: "run", command };
          if (bg !== undefined) input.run_in_background = bg;
          if (yieldMs !== undefined) input.yield_time_ms = yieldMs;
          step1.push({ id: name, bg, yieldMs, isGated, name, rel, token, input });
        }

        const expectedRuns: Array<{ id: string; bg: boolean; requestedMs: number; solo: boolean; firstShell: boolean }> = step1.map((r, k) => ({
          id: r.id,
          bg: r.bg === true,
          requestedMs: r.yieldMs === undefined ? 30_000 : Math.min(r.yieldMs, 120_000),
          solo: step1.length === 1,
          firstShell: k === 0,
        }));
        const invalidIds: string[] = [];
        const canaries: string[] = [];
        let step2Calls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
        const expectedInteractTokens = new Map<string, { token: string; initialDelta: string }>();
        let leftRunningPid: number | null = null;
        let step = 0;
        let failure: unknown;

        const gateway = makeGateway(fixture, async (body) => {
          step += 1;
          try {
            if (step === 1) {
              return sseCalls(step1.map((r) => ({ id: r.id, name: "shell", input: r.input })));
            }
            if (step === 2) {
              const running: Array<{ plan: PlannedRun; sid: string; initialDelta: string }> = [];
              for (const plan of step1) {
                const res = parseBgResult(findToolResult(body, plan.id), plan.id);
                if (plan.isGated) {
                  expect(res.state, `${tag} ${plan.id} ${JSON.stringify(res)}`).toBe("running");
                  expect(typeof res.session_id).toBe("string");
                  expect(existsSync(join(tracker.markers, `${plan.name}.end`))).toBe(false);
                  if (leaveRunning && plan.name === `${tag}_r0`) {
                    leftRunningPid = await waitBgPid(tracker, plan.name);
                  } else {
                    running.push({ plan, sid: res.session_id!, initialDelta: res.output_delta ?? "" });
                  }
                } else if (res.state === "running" && plan.yieldMs !== undefined && plan.yieldMs <= 500 && step1.length > 1) {
                  expect(typeof res.session_id).toBe("string");
                  running.push({ plan, sid: res.session_id!, initialDelta: res.output_delta ?? "" });
                } else {
                  expect(res.state, `${tag} ${plan.id} ${JSON.stringify(res)}`).toBe("completed");
                  expect(res.output_delta ?? "").toContain(plan.token);
                }
              }

              const ops: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
              ops.push({ id: `${tag}_rd`, name: "read_file", input: { path: "other.txt" } });
              if (rng() < 0.6) {
                const fastId = `${tag}_fast`;
                const fastBg = rng() < 0.5 ? false : undefined;
                const fastInput: Record<string, unknown> = { action: "run", command: `printf FAST_${tag}` };
                if (fastBg !== undefined) fastInput.run_in_background = fastBg;
                ops.push({ id: fastId, name: "shell", input: fastInput });
                expectedRuns.push({ id: fastId, bg: false, requestedMs: 30_000, solo: false, firstShell: true });
              }
              if (i % 2 === 0) {
                const badId = `${tag}_bad`;
                const canary = `canary_${tag}.txt`;
                invalidIds.push(badId);
                canaries.push(canary);
                ops.push({
                  id: badId,
                  name: "shell",
                  input: { action: "run", command: `touch ${canary}`, run_in_background: badChoices[i % badChoices.length] },
                });
              }
              for (const item of running) {
                const extraBg = pick(rng, optBoolChoices);
                if (rng() < 0.5) {
                  releaseBgGate(tracker, item.plan.rel);
                  const intId = `${item.plan.name}_int`;
                  const input: Record<string, unknown> = { action: "interact", session_id: item.sid };
                  if (extraBg !== undefined) input.run_in_background = extraBg;
                  ops.push({ id: intId, name: "shell", input });
                  expectedInteractTokens.set(intId, { token: item.plan.token, initialDelta: item.initialDelta });
                } else {
                  const stopId = `${item.plan.name}_stop`;
                  const input: Record<string, unknown> = { action: "stop", session_id: item.sid, force: true };
                  if (extraBg !== undefined) input.run_in_background = extraBg;
                  ops.push({ id: stopId, name: "shell", input });
                }
              }
              step2Calls = ops;
              return sseCalls(step2Calls);
            }
            const order = bgToolOrder(body);
            expect(order.slice(-step2Calls.length), `${tag} step2 order`).toEqual(step2Calls.map((c) => c.id));
            expect(findToolResult(body, `${tag}_rd`) ?? "").toContain(`OTHER_${tag}`);
            for (const c of step2Calls) {
              if (c.name !== "shell") continue;
              const raw = findToolResult(body, c.id);
              expect(raw, `${tag} missing ${c.id}`).toBeTruthy();
              if (invalidIds.includes(c.id)) {
                expectInvalidShellRequest(raw!, `${tag} ${c.id}`);
              } else {
                const parsed = parseBgResult(raw, `${tag} ${c.id}`);
                const okError =
                  parsed.error === undefined ||
                  (c.input.action === "stop" && parsed.state === "stopped" && parsed.error === "CancelledBeforeExecution");
                expect(okError, `${tag} ${c.id} ${raw}`).toBe(true);
                expect(raw!, `${tag} ${c.id}`).not.toContain("ExecutionBusy");
                const expected = expectedInteractTokens.get(c.id);
                if (expected) {
                  expect(expected.initialDelta + (parsed.output_delta ?? ""), `${tag} ${c.id}`).toContain(expected.token);
                }
              }
            }
          } catch (err) {
            failure ??= err;
          }
          return fakeGatewayFinalText(`FUZZ_${tag}`);
        });

        try {
          const runStartMs = performance.now();
          const run = await runBgAsk(fixture, gateway, `Fuzz ${tag}.`);
          const runElapsedMs = Math.ceil(performance.now() - runStartMs);
          if (failure !== undefined) throw failure;
          expect(run.code, `stderr=${run.stderr}`).toBe(0);
          expect(run.stderr).not.toMatch(/panic|SIGSEGV|SIGABRT|fatal/i);
          if (leftRunningPid !== null) {
            expect(await waitForCondition(() => !processAlive(leftRunningPid!), 5_000), `leftRunning pid=${leftRunningPid} alive`).toBe(true);
          }
          expect(await waitForCondition(() => trackedAlivePids(tracker).length === 0, 5_000), `leaked pids`).toBe(true);
          for (const canary of canaries) {
            expect(existsSync(join(fixture.workspace, canary)), `${canary} created`).toBe(false);
          }
          const trace = readTrace(fixture);
          expect(trace).not.toContain("invalid_context");
          for (const exp of expectedRuns) {
            const ev = bgDispatchEvents(fixture.tracePath, exp.id);
            expect(ev, `dispatch count for ${exp.id}`).toHaveLength(1);
            const f = ev[0]!.fields;
            expect(f.v).toBe("1");
            expect(f.tty).toBe("false");
            expect(f.bg).toBe(String(exp.bg));
            expect(f.requested_ms).toBe(String(exp.requestedMs));
            const eff = Number(f.effective_ms);
            if (exp.bg) {
              expect(eff, `${exp.id} effective_ms`).toBe(0);
              expect(f.deferred, `${exp.id} deferred`).toBe("false");
            } else {
              const candidates = exp.solo
                ? [exp.requestedMs > 0 && exp.requestedMs < 10_000 ? 10_000 : exp.requestedMs]
                : exp.requestedMs > 0 && exp.requestedMs < 10_000
                  ? [exp.requestedMs, 10_000]
                  : [exp.requestedMs];
              // A later shell call in the same step is clamped by the remaining 120 s step-wait budget.
              const minBudget = exp.firstShell ? 120_000 : Math.max(0, 120_000 - runElapsedMs - 5);
              const okEff = candidates.some((want) => eff >= Math.min(want, minBudget) && eff <= want);
              expect(okEff, `${exp.id} effective_ms=${eff} req=${exp.requestedMs} minBudget=${minBudget} firstShell=${exp.firstShell}`).toBe(true);
            }
          }
          for (const badId of invalidIds) {
            expectNoExecOrPermission(trace, badId);
            expect(bgDispatchEvents(fixture.tracePath, badId)).toEqual([]);
          }
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          throw new Error(`seed=0x${seed.toString(16)} ${tag}: ${msg}\n${traceTail(fixture.tracePath)}`);
        } finally {
          await cleanupBgTracker(tracker);
          releaseFixtureNow(fixture);
        }
      }
    },
    120_000,
  );
});

describe("shell run_in_background stable gate", () => {
  const stableTest = test.skipIf(BG_IS_DEV_BUILD);

  stableTest(
    "omits run_in_background from schema and rejects it on all actions",
    async () => {
      const fixture = await createFixture();
      const baseCases = [
        { action: "run", base: { action: "run", command: "touch canary_r.txt" }, canary: "canary_r.txt" },
        { action: "interact", base: { action: "interact", session_id: "s1" }, canary: null },
        { action: "stop", base: { action: "stop", session_id: "s1" }, canary: null },
      ] as const;
      const calls: Array<{ id: string; input: Record<string, unknown>; fooKey: string; isFoo: boolean }> = [];
      for (const c of baseCases) {
        const fooId = `foo_${c.action}`;
        calls.push({ id: fooId, input: { ...c.base, foo: true }, fooKey: fooId, isFoo: true });
        for (const [idx, val] of ([true, false, 1] as const).entries()) {
          calls.push({
            id: `bg_${c.action}_${idx}`,
            input: { ...c.base, run_in_background: val },
            fooKey: fooId,
            isFoo: false,
          });
        }
      }
      const results = new Map<string, string>();
      let step = 0;
      let pendingId: string | null = null;
      const gateway = makeGateway(fixture, (body) => {
        if (pendingId !== null) {
          const found = findToolResult(body, pendingId);
          if (found !== null) results.set(pendingId, found);
          pendingId = null;
        }
        const idx = Math.floor(step / 2);
        const isRead = step % 2 === 1;
        step += 1;
        if (idx >= calls.length) return fakeGatewayFinalText("STABLE_DONE");
        if (isRead) return fakeGatewayToolCall(`sep_${idx}`, "read_file", { path: "ok.txt" });
        const entry = calls[idx]!;
        pendingId = entry.id;
        return fakeGatewayToolCall(entry.id, "shell", entry.input);
      });
      const run = await runBgAsk(fixture, gateway, "Check stable gate.", { modeFlag: "--auto" });
      expect(run.code, `stderr=${run.stderr}`).toBe(0);
      const shellTool = bgShellToolFrom(gateway.requests[0]!.body);
      expect(shellTool).toBeDefined();
      expect(Object.keys(shellTool.inputSchema?.properties ?? {})).toEqual([...BG_ASK_KEYS]);
      expect(shellTool.inputSchema?.properties?.run_in_background).toBeUndefined();
      expect(JSON.stringify(shellTool)).not.toContain("still ends when fx exits");

      const compareBin = process.env.FX_COMPARE_STABLE_BIN;
      if (compareBin) {
        const cmpFixture = await createFixture();
        const cmpGateway = makeGateway(cmpFixture, () => fakeGatewayFinalText("CMP_OK"));
        const cmpRun = await runBgAsk(cmpFixture, cmpGateway, "Compare stable schema.", { bin: compareBin });
        expect(cmpRun.code, `stderr=${cmpRun.stderr}`).toBe(0);
        const cmpShell = bgShellToolFrom(cmpGateway.requests[0]!.body);
        expect(JSON.stringify(shellTool)).toBe(JSON.stringify(cmpShell));
      }

      const trace = readTrace(fixture);
      for (const entry of calls) {
        const raw = results.get(entry.id);
        expect(raw, `missing result for ${entry.id}`).toBeDefined();
        expectInvalidShellRequest(raw!, entry.id);
        expectNoExecOrPermission(trace, entry.id);
        if (!entry.isFoo) {
          const fooRaw = results.get(entry.fooKey)!;
          expect(raw, entry.id).toBe(fooRaw.replace("foo", "run_in_background"));
        }
      }
      expect(existsSync(join(fixture.workspace, "canary_r.txt"))).toBe(false);
    },
    TIMEOUT * 2,
  );
});
