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
import { createServer, type AddressInfo, type Server } from "node:net";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  runFx,
} from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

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

  private constructor(server: Server) {
    this.server = server;
  }

  static async start(): Promise<WatchProxy> {
    const proxy = new WatchProxy(createServer());
    proxy.server.on("connection", (socket) => {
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
