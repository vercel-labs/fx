import { afterEach, describe, expect, test } from "bun:test";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { RAW_ANSWER, RAW_KEYS, RAW_STATE, expectRawRetry, rawRequests } from "./mcp-raw-rounds";
import { startIdleDropProxy, type IdleDrop } from "./fixtures/idle-drop-proxy";
import {
  startContentLengthMcpHttpFixture,
  type ContentLengthResponseType,
} from "./fixtures/mcp-content-length-http";
import {
  MODERN_HTTP_TOOL_RESULT,
  MODERN_MCP_VERSION,
  startModernMcpHttpFixture,
  structuredDuplicateResult,
  type ModernHttpMode,
} from "./fixtures/mcp-modern-http";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const MODEL = "openai/gpt-5";
const TOOL_NAME = "mcp_fixture_echo";
// How the compact view names that tool: its server, then what the tool does.
const TOOL_ROW = "Fixture to echo";

let cleanupRoot: string | null = null;
let fixture: ReturnType<typeof startModernMcpHttpFixture> | null = null;
let contentLengthFixture: Awaited<
  ReturnType<typeof startContentLengthMcpHttpFixture>
> | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
let tui: TmuxSession | null = null;
let proxy: Awaited<ReturnType<typeof startIdleDropProxy>> | null = null;

afterEach(async () => {
  const activeTui = tui;
  const activeGateway = gateway;
  const activeFixture = fixture;
  const activeContentLengthFixture = contentLengthFixture;
  const activeProxy = proxy;
  const activeCleanupRoot = cleanupRoot;
  tui = null;
  gateway = null;
  fixture = null;
  contentLengthFixture = null;
  proxy = null;
  cleanupRoot = null;

  if (activeTui) await activeTui.kill();
  activeGateway?.stop();
  activeProxy?.stop();
  activeFixture?.stop();
  if (activeContentLengthFixture) await activeContentLengthFixture.stop();
  if (activeCleanupRoot) {
    rmSync(activeCleanupRoot, { recursive: true, force: true });
  }
});

function createRoot(
  label: string,
  activeFixture: { url: string },
  operationTimeoutMs = 5_000,
  required = false,
) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-mcp-http-${label}-`)));
  cleanupRoot = root;
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({}),
  );
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "http",
          url: activeFixture.url,
          headers: { "X-Workspace": "one" },
          ...(required ? { required: true } : {}),
          startup_timeout_ms: 5_000,
          operation_timeout_ms: operationTimeoutMs,
        },
      },
    }),
  );
  return { root, home, workspace, traceLogPath: join(root, "fx-trace.log") };
}

function createEmptyRoot(label: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-mcp-http-${label}-`)));
  cleanupRoot = root;
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
  writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));
  return { root, home, workspace, traceLogPath: join(root, "fx-trace.log") };
}

function fixtureEnv(
  root: ReturnType<typeof createRoot>,
  activeGateway: ReturnType<typeof startFakeGateway>,
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-mcp-http-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: activeGateway.baseUrl,
    FX_GATEWAY_CHAT_URL: activeGateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: activeGateway.chatUrl,
    FX_MODEL: MODEL,
    FX_TRACE_LOG: root.traceLogPath,
    FX_TRACE_SCOPES: "mcp",
  };
}

function startToolGateway(finalText: string) {
  return startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
    fakeGatewayFinalText(finalText),
  ], {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

function toolResultText(
  body: string,
  toolCallId: string,
  outputType: "text" | "error-text" = "text",
): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const result = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((part) =>
      part.type === "tool-result" && part.toolCallId === toolCallId
    );
  if (!result) throw new Error(`Missing tool result for ${toolCallId}`);
  const output = result.output as Record<string, unknown>;
  if (output.type !== outputType || typeof output.value !== "string") {
    throw new Error(`Invalid tool result for ${toolCallId}`);
  }
  return output.value;
}

/** The most an unsized MCP tool result gives the model when the workspace sets no smaller `max_tool_result_bytes`. */
const DEFAULT_RESULT_CAP_BYTES = 16 * 1024;

/**
 * What the model gets for an unsaved (`--no-save`) MCP result over the cap
 * (`src/core/session/result_store.zig` `prepareUnsavedPreview`): the exact same
 * head+tail preview of the deduplicated envelope as a saved v2 session, without
 * a handle.
 */
function cutModelEnvelope(envelope: string): string {
  const storedBytes = Buffer.byteLength(envelope);
  const digits = String(storedBytes).length;
  const savedHandleBytes = "result-".length + 64 + ".txt".length;
  const savedWrapperBytes =
    '<tool_result_preview handle="'.length +
    savedHandleBytes +
    '" stored_bytes="'.length +
    digits +
    '">\n'.length +
    "\n</tool_result_preview>\n<tool_result_handle>".length +
    savedHandleBytes +
    "</tool_result_handle>\nFull result is stored outside session JSON. Use read_tool_result with this handle to inspect a byte range or literal query.".length;
  const budget = DEFAULT_RESULT_CAP_BYTES - savedWrapperBytes;
  const markerMaxBytes = "\n... [omitted ".length + digits + " of ".length + digits + " bytes] ...\n".length;
  const avail = budget - markerMaxBytes;
  const headEnd = avail - Math.floor(avail / 2);
  const tailStart = storedBytes - (avail - headEnd);
  const omitted = tailStart - headEnd;
  const preview =
    envelope.slice(0, headEnd) +
    `\n... [omitted ${omitted} of ${storedBytes} bytes] ...\n` +
    envelope.slice(tailStart);
  return `<tool_result_preview stored_bytes="${storedBytes}">\n${preview}\n</tool_result_preview>\nFull result was not saved (--no-save); no handle is available.`;
}

function preserveHttpFailure(
  label: string,
  root: ReturnType<typeof createRoot>,
  result: Awaited<ReturnType<typeof runFx>>,
  activeFixture: ReturnType<typeof startModernMcpHttpFixture>,
  activeGateway: ReturnType<typeof startFakeGateway>,
  force = false,
): void {
  if (result.code === 0 && !force) return;
  cleanupRoot = null;
  writeFileSync(join(root.root, "fx-stdout.log"), result.stdout);
  writeFileSync(join(root.root, "fx-stderr.log"), result.stderr);
  writeFileSync(
    join(root.root, "failure.json"),
    JSON.stringify({
      label,
      result,
      fixtureRequests: activeFixture.requests,
      gatewayRequests: activeGateway.requests.map((request) => request.body),
    }, null, 2),
  );
  throw new Error(`fx ${label} failed; retained artifacts: ${root.root}`);
}

function assertModernWire(
  activeFixture: ReturnType<typeof startModernMcpHttpFixture>,
) {
  // The listen for list changes is its own request, so it may land before
  // or after tools/list.
  const methods = activeFixture.requests.map((entry) => entry.message.method);
  expect(methods.filter((method) => method !== "subscriptions/listen")).toEqual([
    "server/discover",
    "tools/list",
    "tools/call",
  ]);
  expect(methods[0]).toBe("server/discover");
  expect(methods.filter((method) => method === "subscriptions/listen")).toHaveLength(1);
  expect(activeFixture.httpMethods).toEqual(methods.map(() => "POST"));
  for (const entry of activeFixture.requests) {
    const meta = entry.message.params?._meta;
    expect(meta?.["io.modelcontextprotocol/protocolVersion"]).toBe(
      MODERN_MCP_VERSION,
    );
    expect(meta?.["io.modelcontextprotocol/clientCapabilities"]).toEqual({});
    expect(entry.headers.accept).toBe(
      "application/json, text/event-stream",
    );
    expect(entry.headers["mcp-protocol-version"]).toBe(MODERN_MCP_VERSION);
    expect(entry.headers["mcp-method"]).toBe(entry.message.method);
    expect(entry.headers["x-workspace"]).toBe("one");
    expect(entry.headers["mcp-session-id"]).toBeUndefined();
    expect(entry.headers["last-event-id"]).toBeUndefined();
  }
  const call = activeFixture.requests.find((entry) => entry.message.method === "tools/call")!;
  expect(call.headers["mcp-name"]).toBe("echo");
  expect(call.headers["mcp-param-text"]).toBe("hello");
}

describe("modern MCP Streamable HTTP", () => {
  test("an OAuth-configured server failure does not invent an authentication challenge", async () => {
    let hits = 0;
    const failing = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch() {
        hits += 1;
        return new Response("server unavailable", { status: 500 });
      },
    });
    const root = createRoot("oauth-server-failure", { url: `http://127.0.0.1:${failing.port}/mcp` });
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: {
        fixture: {
          type: "http",
          url: `http://127.0.0.1:${failing.port}/mcp`,
          oauth: { client_id: "fixture-client" },
          startup_timeout_ms: 1_000,
        },
      },
    }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("search_fixture", "toolbox", { search: "fixture", server: "fixture" }),
      fakeGatewayFinalText("Server failure observed."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    try {
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Find the fixture tools"], {
        cwd: root.workspace,
        env: {
          HOME: root.home,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_SOUND: "0",
          AI_GATEWAY_API_KEY: "local-fixture-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_MODEL: MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        },
        timeoutMs: 15_000,
      });
      expect(result.code).toBe(0);
      expect(hits).toBeGreaterThan(0);
      expect(gateway.requests.length).toBe(2);
      expect(gateway.requests[1]!.body).not.toContain("authentication_required");
    } finally {
      failing.stop(true);
    }
  }, 20_000);

  test("MongoDB-like session-required discovery falls back to legacy initialize", async () => {
    fixture = startModernMcpHttpFixture("legacy_session_required");
    const root = createRoot("mongodb-legacy-fallback", fixture);

    const result = await runFx(
      ["mcp", "show", "fixture"],
      {
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: root.traceLogPath,
          FX_TRACE_SCOPES: "mcp",
        },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    expect(result.stdout).toContain("status     ready · 1 tool");
    expect(result.stdout).toContain("version    2025-11-25");
    expect(result.stdout).toContain("echo  MongoDB managed compatibility fixture");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "initialize",
      "notifications/initialized",
      "tools/list",
    ]);
  }, 25_000);

  test("GitMCP-like plain-text discovery error falls back to legacy initialize", async () => {
    fixture = startModernMcpHttpFixture("legacy_plaintext_session_required");
    const root = createRoot("gitmcp-legacy-fallback", fixture);

    const result = await runFx(
      ["mcp", "show", "fixture"],
      {
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: root.traceLogPath,
          FX_TRACE_SCOPES: "mcp",
        },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    expect(result.stdout).toContain("status     ready · 1 tool");
    expect(result.stdout).toContain("version    2025-03-26");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "initialize",
      "notifications/initialized",
      "tools/list",
    ]);
  }, 25_000);

  test("a plain-text discovery rejection fails closed without aborting fx", async () => {
    fixture = startModernMcpHttpFixture("legacy_plaintext_auth_rejection");
    const root = createRoot("plaintext-auth-rejection", fixture);

    const result = await runFx(
      ["mcp", "show", "fixture"],
      {
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_TRACE_LOG: root.traceLogPath,
          FX_TRACE_SCOPES: "mcp",
        },
        timeoutMs: 20_000,
      },
    );

    // A 400 with a body that isn't JSON-RPC means a 2025 server (VER-04), so
    // fx tries initialize; that fails too, and the server is left unusable.
    // With no WWW-Authenticate challenge there is no sign-in to offer.
    expect(result.code).toBe(1);
    expect(result.stdout).toContain("status     retrying");
    expect(result.stdout).toContain("error      it refused or never answered fx's initialize request");
    expect(result.stdout + result.stderr).not.toContain("InvalidJsonResponse");
    expect(result.stderr).not.toContain("panic");
    expect(fixture.requests.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "initialize",
    ]);
  }, 25_000);

  test.each([
    ["is missing", (dir: string) => join(dir, "missing.pem")],
    ["holds no certificate", (dir: string) => { writeFileSync(join(dir, "notes.pem"), "not a certificate\n"); return join(dir, "notes.pem"); }],
  ])("an SSL_CERT_FILE that %s is the reason an HTTPS server is down", async (_what, makeFile) => {
    let connections = 0;
    const listener = createServer((socket) => { connections += 1; socket.destroy(); });
    await new Promise<void>((resolve) => listener.listen(0, "127.0.0.1", resolve));
    const port = (listener.address() as AddressInfo).port;
    const url = `https://127.0.0.1:${port}/mcp`;
    const root = createRoot("bad-ssl-cert-file", { url });
    // `fx mcp show` waits out the startup time of a server that is retrying.
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: { fixture: { type: "http", url, startup_timeout_ms: 1_000 } },
    }));
    try {
      const result = await runFx(["mcp", "show", "fixture"], {
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          SSL_CERT_FILE: makeFile(root.root),
        },
        timeoutMs: 20_000,
      });
      expect(result.code).toBe(1);
      expect(result.stdout).toContain("error      SSL_CERT_FILE is set but could not be read or has no certificate");
      expect(connections).toBe(0);
    } finally {
      listener.close();
    }
  }, 25_000);

  test("top-level mcp add persists HTTP and a later ask calls it", async () => {
    fixture = startModernMcpHttpFixture("json");
    const root = createEmptyRoot("top-level-add");
    const added = await runFx(
      ["mcp", "add", "fixture", fixture.url],
      {
        cwd: root.workspace,
        env: {
          HOME: root.home,
          AI_GATEWAY_API_KEY: undefined,
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
        },
      },
    );
    expect(added.code).toBe(0);
    expect(added.stdout).toBe("Added fixture to ~/.fx/mcp.json.\n");
    const methods = (from: number) => fixture!.requests.slice(from).map((entry) => entry.message.method).filter((method) => method !== "subscriptions/listen");
    // add connects once to see whether the server needs a login; this one doesn't.
    expect(methods(0)).toEqual(["server/discover", "tools/list"]);
    // --no-login adds without contacting the server.
    const atAdd = fixture.requests.length;
    const quiet = await runFx(
      ["mcp", "add", "--no-login", "quiet", fixture.url],
      { cwd: root.workspace, env: { HOME: root.home, AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0" } },
    );
    expect(quiet.code).toBe(0);
    expect(fixture.requests).toHaveLength(atAdd);
    expect((await runFx(["mcp", "remove", "quiet"], { cwd: root.workspace, env: { HOME: root.home, FX_AUTO_UPGRADE: "0" } })).code).toBe(0);

    gateway = startFakeGateway([
      fakeGatewayToolCall("top_level_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("top_level_call", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
      fakeGatewayFinalText("TOP_LEVEL_HTTP_MCP_READY"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the HTTP MCP echo tool."],
      { cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000 },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOP_LEVEL_HTTP_MCP_READY");
    expect(methods(atAdd)).toEqual([
      "server/discover",
      "tools/list",
      "tools/call",
    ]);
  }, 25_000);

  for (
    const responseType of ["json", "sse"] as const satisfies readonly ContentLengthResponseType[]
  ) {
    test(`fixed-length ${responseType} responses complete without waiting for the connection to close`, async () => {
      contentLengthFixture = await startContentLengthMcpHttpFixture(responseType);
      const root = createRoot(`content-length-${responseType}`, contentLengthFixture);
      gateway = startToolGateway(`Fixed-length ${responseType} complete.`);

      const result = await runFx(
        [
          "ask",
          "--json",
          "--auto",
          "--no-save",
          `Call the fixed-length ${responseType} fixture.`,
        ],
        {
          cwd: root.workspace,
          env: fixtureEnv(root, gateway),
          timeoutMs: 20_000,
        },
      );

      if (result.code !== 0) {
        const signal = result.signal ?? "none";
        throw new Error(
          `fixed-length ${responseType} failed signal=${signal} ` +
            `stderr=${JSON.stringify(result.stderr)}`,
        );
      }
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain(
        `Fixed-length ${responseType} complete.`,
      );
      expect(contentLengthFixture.failure).toBeUndefined();
      // The connection stays open, so each answer ends at its Content-Length;
      // the listen gets the -32601 of a server without subscriptions.
      expect(
        contentLengthFixture.requests.map((entry) => entry.message.method)
          .filter((method) => method !== "subscriptions/listen"),
      ).toEqual(["server/discover", "tools/list", "tools/call"]);
    }, 30_000);
  }

  // A load balancer drops a keep-alive connection once it sits idle, by
  // resetting it or by closing it. fx keeps connections for the next request,
  // so each later call must find its connection gone and go out on a new one,
  // once, instead of failing until fx restarts.
  for (const drop of ["reset", "close"] as const satisfies readonly IdleDrop[]) {
    test(`tool calls after the server ${drop === "reset" ? "reset" : "closed"} an idle connection go through, each once`, async () => {
      contentLengthFixture = await startContentLengthMcpHttpFixture("json");
      proxy = await startIdleDropProxy(contentLengthFixture.url, drop);
      const root = createRoot(`idle-${drop}`, proxy);
      // Each call comes after the proxy dropped every connection fx kept.
      const later = (id: string, text: string) => async () => {
        await Bun.sleep(600);
        return fakeGatewayToolCall(id, "toolbox", { run: TOOL_NAME, arguments: { text } });
      };
      gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        later("call_one", "one"),
        later("call_two", "two"),
        later("call_three", "three"),
        fakeGatewayFinalText("Idle connections replaced."),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });

      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Call the echo tool three times."],
        { cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 30_000 },
      );

      expect(result.code).toBe(0);
      const last = gateway.requests.at(-1)?.body ?? "";
      for (const [id, text] of [["call_one", "one"], ["call_two", "two"], ["call_three", "three"]]) {
        expect(toolResultText(last, id)).toContain(`${MODERN_HTTP_TOOL_RESULT}:${text}`);
      }
      // None was sent twice.
      expect(
        contentLengthFixture.requests
          .filter((entry) => entry.message.method === "tools/call")
          .map((entry) => entry.message.params?.arguments?.text),
      ).toEqual(["one", "two", "three"]);
      expect(proxy.dropped).toBeGreaterThanOrEqual(3);
    }, 40_000);
  }

  test("live Tools subscription coalesces a storm and atomically exposes the changed tool", async () => {
    fixture = startModernMcpHttpFixture("cache_subscription");
    const root = createRoot("cache-subscription", fixture);
    const freshTool = "mcp_fixture_fresh";
    gateway = startFakeGateway([
      fakeGatewayToolCall("activate_subscription", "toolbox", { search: "echo" }),
      async () => {
        await Bun.sleep(100);
        return fakeGatewayToolCall("search_fresh", "toolbox", { search: "fresh" });
      },
      fakeGatewayToolCall("select_fresh", "toolbox", { open: freshTool }),
      fakeGatewayToolCall("call_fresh", "toolbox", { run: freshTool, arguments: { text: "changed" } }),
      fakeGatewayFinalText("Live cache refresh complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the live MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Live cache refresh complete.",
    );
    expect(fixture.currentToolName).toBe("fresh");
    expect(fixture.toolsListCalls).toBe(2);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    const toolCalls = fixture.requests.filter((entry) =>
      entry.message.method === "tools/call"
    );
    expect(toolCalls).toHaveLength(1);
    expect(toolCalls[0]?.message.params?.name).toBe("fresh");
    expect(gateway.requests.some((entry) => entry.body.includes(freshTool)))
      .toBe(true);
    const cancellationDeadline = Date.now() + 5_000;
    while (fixture.cancelledListens === 0 && Date.now() < cancellationDeadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledListens).toBe(1);
  }, 30_000);

  test("failed subscription refresh retains the last valid stale snapshot", async () => {
    fixture = startModernMcpHttpFixture("cache_failed_refresh");
    const root = createRoot("cache-failed-refresh", fixture);
    gateway = startFakeGateway([
      fakeGatewayToolCall("activate_failed_refresh", "toolbox", { search: "echo" }),
      async () => {
        await Bun.sleep(100);
        return fakeGatewayToolCall("search_stale", "toolbox", { search: "echo" });
      },
      fakeGatewayToolCall("select_stale", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_stale", "toolbox", { run: TOOL_NAME, arguments: { text: "stale" } }),
      fakeGatewayFinalText("Stale cache fallback complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the stale MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Stale cache fallback complete.",
    );
    const toolsListRequests = fixture.requests.filter((entry) =>
      entry.message.method === "tools/list"
    );
    // A stale list is listed again on each next need (CAT-05), never more:
    // two searches, the select and the call are four needs.
    expect(toolsListRequests.length).toBeGreaterThanOrEqual(2);
    expect(toolsListRequests.length).toBeLessThanOrEqual(4);
    expect(new Set(toolsListRequests.map((entry) => entry.message.id)).size)
      .toBe(toolsListRequests.length);
    // The failed refreshes leave the last good list in use.
    expect(toolResultText(gateway.requests[4]!.body, "call_stale")).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:stale`,
    );
    expect(result.stderr).not.toContain("Bearer");
  }, 30_000);

  test("partial subscription acknowledgement closes the listener and falls back to TTL", async () => {
    fixture = startModernMcpHttpFixture("cache_partial_ack");
    const root = createRoot("cache-partial-ack", fixture);
    let callsAfterFirstSearch = 0;
    gateway = startFakeGateway([
      fakeGatewayToolCall("activate_partial_ack", "toolbox", { search: "echo" }),
      async () => {
        callsAfterFirstSearch = fixture!.toolsListCalls;
        await Bun.sleep(100);
        return fakeGatewayToolCall("search_after_ttl", "toolbox", { search: "echo" });
      },
      fakeGatewayFinalText("TTL fallback complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use TTL after the unsupported filter."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(callsAfterFirstSearch).toBeGreaterThanOrEqual(1);
    expect(fixture.toolsListCalls).toBe(callsAfterFirstSearch + 1);
    expect(fixture.cancelledListens).toBe(1);
  }, 30_000);

  test("server subscription cancellation falls back to TTL", async () => {
    fixture = startModernMcpHttpFixture("cache_server_cancel");
    const root = createRoot("cache-server-cancel", fixture);
    let callsAfterFirstSearch = 0;
    gateway = startFakeGateway([
      fakeGatewayToolCall("activate_server_cancel", "toolbox", { search: "echo" }),
      async () => {
        callsAfterFirstSearch = fixture!.toolsListCalls;
        await Bun.sleep(100);
        return fakeGatewayToolCall("search_after_server_cancel", "toolbox", { search: "echo" });
      },
      fakeGatewayFinalText("Server cancellation TTL fallback complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use TTL after server cancellation."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(callsAfterFirstSearch).toBeGreaterThanOrEqual(1);
    expect(fixture.toolsListCalls).toBe(callsAfterFirstSearch + 1);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    expect(fixture.cancelledListens).toBe(1);
  }, 30_000);

  test("unexpected subscription acknowledgement filter closes once and falls back to TTL", async () => {
    fixture = startModernMcpHttpFixture("cache_unexpected_ack");
    const root = createRoot("cache-unexpected-ack", fixture);
    let callsAfterFirstSearch = 0;
    gateway = startFakeGateway([
      fakeGatewayToolCall("activate_unexpected_ack", "toolbox", { search: "echo" }),
      async () => {
        callsAfterFirstSearch = fixture!.toolsListCalls;
        await Bun.sleep(100);
        return fakeGatewayToolCall("search_after_unexpected_ack", "toolbox", { search: "echo" });
      },
      fakeGatewayFinalText("Unexpected acknowledgement TTL fallback complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use TTL after the unexpected filter."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(callsAfterFirstSearch).toBeGreaterThanOrEqual(1);
    expect(fixture.toolsListCalls).toBe(callsAfterFirstSearch + 1);
    expect(fixture.requests.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    expect(fixture.cancelledListens).toBe(1);
  }, 30_000);

  test("list invalidation before send rejects the frozen old tool", async () => {
    fixture = startModernMcpHttpFixture("cache_invalidate_before_send");
    const root = createRoot("cache-invalidate-before-send", fixture);
    const freshTool = "mcp_fixture_fresh";
    gateway = startFakeGateway([
      fakeGatewayToolCall("select_old", "toolbox", { open: TOOL_NAME }),
      async () => {
        await fixture!.waitForSubscription();
        fixture!.invalidateTools();
        await Bun.sleep(100);
        return fakeGatewayToolCall("call_old", "toolbox", { run: TOOL_NAME, arguments: { text: "old" } });
      },
      fakeGatewayToolCall("search_fresh", "toolbox", { search: "fresh" }),
      fakeGatewayToolCall("select_fresh", "toolbox", { open: freshTool }),
      fakeGatewayToolCall("call_fresh", "toolbox", { run: freshTool, arguments: { text: "new" } }),
      fakeGatewayFinalText("Pre-send invalidation complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Do not send the invalidated tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const calls = fixture.requests.filter((entry) =>
      entry.message.method === "tools/call"
    );
    // After list_changed the old tool is gone: fx re-fetches before the
    // call and refuses it unsent (CAT-05). Waits for N31.
    expect(calls.map((entry) => entry.message.params?.name)).toEqual(["fresh"]);
    expect(fixture.toolsListCalls).toBe(2);
    // The run's result says the tool is gone in toolbox's words, not the
    // generic unsupported-tool text a direct call of it gets.
    expect(toolResultText(gateway.requests[2]!.body, "call_old", "error-text")).toBe(
      `${TOOL_NAME} is no longer available. Use toolbox search to find current tools.`,
    );
    expect(gateway.requests.some((entry) => entry.body.includes(freshTool)))
      .toBe(true);
  }, 30_000);

  for (
    const cacheCase of [
      { mode: "cache_fresh", delayMs: 0, expectedLists: 1 },
      { mode: "cache_ttl_zero", delayMs: 0, expectedLists: 2 },
      { mode: "cache_ttl_negative", delayMs: 0, expectedLists: 2 },
      { mode: "cache_ttl_expiry", delayMs: 100, expectedLists: 2 },
    ] as const
  ) {
    test(`${cacheCase.mode} uses the expected Tools cache snapshot`, async () => {
      fixture = startModernMcpHttpFixture(cacheCase.mode);
      const root = createRoot(cacheCase.mode, fixture);
      gateway = startFakeGateway([
        fakeGatewayToolCall("activate_cache", "toolbox", { search: "echo" }),
        // Servers start when first needed, so the first search loads the
        // list; the second shows whether it was kept.
        async () => {
          await Bun.sleep(cacheCase.delayMs);
          return fakeGatewayToolCall("search_cache", "toolbox", { search: "echo" });
        },
        fakeGatewayFinalText("Cache timing observed."),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });

      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Search the MCP cache."],
        {
          cwd: root.workspace,
          env: fixtureEnv(root, gateway),
          timeoutMs: 20_000,
        },
      );

      preserveHttpFailure(
        cacheCase.mode,
        root,
        result,
        fixture,
        gateway,
        fixture.toolsListCalls !== cacheCase.expectedLists,
      );
      expect(result.code).toBe(0);
      expect(fixture.toolsListCalls).toBe(cacheCase.expectedLists);
    }, 30_000);
  }

  test("delayed pagination preserves the first page absolute expiry", async () => {
    fixture = startModernMcpHttpFixture("cache_delayed_pagination");
    const root = createRoot("cache-delayed-pagination", fixture);
    gateway = startFakeGateway([
      fakeGatewayToolCall("search_delayed_catalog", "toolbox", { search: "second" }),
      // Right after the first list: fresh only if its expiry ran from the
      // last page, not the first (D42).
      fakeGatewayToolCall("search_again", "toolbox", { search: "second" }),
      fakeGatewayFinalText("Delayed pagination expiry observed."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Search the delayed MCP catalog."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(fixture.toolsListCalls).toBe(4);
    expect(fixture.toolPageResponses.map((page) => page.cursor)).toEqual([
      undefined,
      "p2",
      undefined,
      "p2",
    ]);
    expect(
      fixture.toolPageResponses[1]!.sentAtMs -
        fixture.toolPageResponses[0]!.sentAtMs,
    ).toBeGreaterThanOrEqual(200);
    expect(
      fixture.toolPageResponses[3]!.sentAtMs -
        fixture.toolPageResponses[2]!.sentAtMs,
    ).toBeGreaterThanOrEqual(200);
  }, 30_000);

  test("empty nextCursor is transmitted unchanged and completes pagination", async () => {
    fixture = startModernMcpHttpFixture("cache_empty_cursor");
    const root = createRoot("cache-empty-cursor", fixture);
    gateway = startFakeGateway([
      fakeGatewayToolCall("search_empty_cursor_catalog", "toolbox", { search: "second" }),
      fakeGatewayFinalText("Empty cursor pagination complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Search the empty-cursor MCP catalog."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const pages = fixture.requests.filter((entry) =>
      entry.message.method === "tools/list"
    );
    expect(pages).toHaveLength(2);
    expect(pages[0]?.message.params?.cursor).toBeUndefined();
    expect(pages[1]?.message.params?.cursor).toBe("");
  }, 30_000);

  for (const mode of ["json", "sse"] as ModernHttpMode[]) {
    test(`fresh fx ask calls the request-scoped ${mode.toUpperCase()} fixture`, async () => {
      fixture = startModernMcpHttpFixture(mode);
      const root = createRoot(`ask-${mode}`, fixture);
      gateway = startToolGateway(`${mode} MCP HTTP complete.`);

      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", `Call the ${mode} HTTP fixture.`],
        {
          cwd: root.workspace,
          env: fixtureEnv(root, gateway),
          timeoutMs: 20_000,
        },
      );

      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain(
        `${mode} MCP HTTP complete.`,
      );
      expect(gateway.requests[2]?.body).toContain(
        `${MODERN_HTTP_TOOL_RESULT}:hello`,
      );
      assertModernWire(fixture);
    }, 30_000);
  }

  test("fresh fx ask delegates unsupported input and output schema assertions", async () => {
    fixture = startModernMcpHttpFixture("server_authoritative_schema");
    const root = createRoot("server-authoritative-schema", fixture, 5_000, true);
    gateway = startToolGateway("Server-authoritative schema complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the schema fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    preserveHttpFailure(
      "server-authoritative-schema",
      root,
      result,
      fixture,
      gateway,
    );
    expect(JSON.parse(result.stdout).output).toContain(
      "Server-authoritative schema complete.",
    );
    expect(gateway.requests[2]?.body).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:hello`,
    );
    // The server's schema reaches the model as it wrote it, in toolbox's
    // open result, where its quotes arrive escaped.
    expect(gateway.requests.some((request) =>
      request.body.includes("^(?!blocked$).+$")
    )).toBe(true);
    expect(fixture.requests.find((entry) => entry.message.method === "tools/call")?.message.params?.arguments).toEqual({
      text: "hello",
    });
    expect(readFileSync(root.traceLogPath, "utf8")).not.toContain(
      "connection failed for server fixture: InvalidSchema",
    );
    assertModernWire(fixture);
  }, 30_000);

  test("fresh fx ask sends a structured tool result once when its text repeats it", async () => {
    fixture = startModernMcpHttpFixture("structured_duplicate");
    const root = createRoot("structured-duplicate", fixture, 5_000, true);
    gateway = startToolGateway("Structured duplicate complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the duplicate fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    preserveHttpFailure("structured-duplicate", root, result, fixture, gateway);
    expect(JSON.parse(result.stdout).output).toContain(
      "Structured duplicate complete.",
    );
    const modelResult = toolResultText(gateway.requests[2]!.body, "call_mcp");
    expect(modelResult).toBe(
      `{"server":"fixture","tool":"${TOOL_NAME}","result":{"content":[],"structuredContent":{"echo":"${MODERN_HTTP_TOOL_RESULT}:hello","ok":true},"isError":false}}`,
    );
    expect(modelResult.split(`${MODERN_HTTP_TOOL_RESULT}:hello`)).toHaveLength(2);
    assertModernWire(fixture);
  }, 30_000);

  test("fresh fx ask keeps a text copy that carries annotations or _meta as the server sent it", async () => {
    fixture = startModernMcpHttpFixture("structured_duplicate_annotated");
    const root = createRoot("structured-duplicate-annotated", fixture, 5_000, true);
    gateway = startToolGateway("Structured annotated complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the duplicate fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    preserveHttpFailure("structured-duplicate-annotated", root, result, fixture, gateway);
    expect(JSON.parse(result.stdout).output).toContain("Structured annotated complete.");
    const sent = structuredDuplicateResult("structured_duplicate_annotated", `${MODERN_HTTP_TOOL_RESULT}:hello`)!;
    // `structuredContent` holds none of an item's `annotations` or `_meta`, so neither item is a copy.
    expect(toolResultText(gateway.requests[2]!.body, "call_mcp")).toBe(
      JSON.stringify({ server: "fixture", tool: TOOL_NAME, result: { ...sent, isError: false } }),
    );
    assertModernWire(fixture);
  }, 30_000);

  test("fresh fx ask gives the model an error result whole when its text repeats its structured content", async () => {
    fixture = startModernMcpHttpFixture("structured_duplicate_error");
    const root = createRoot("structured-duplicate-error", fixture, 5_000, true);
    gateway = startToolGateway("Structured error complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the duplicate fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    preserveHttpFailure("structured-duplicate-error", root, result, fixture, gateway);
    expect(JSON.parse(result.stdout).output).toContain("Structured error complete.");
    const sent = structuredDuplicateResult("structured_duplicate_error", `${MODERN_HTTP_TOOL_RESULT}:hello`)!;
    // Nothing is dropped from an error result: the model gets its content as the server sent it.
    expect(toolResultText(gateway.requests[2]!.body, "call_mcp", "error-text")).toBe(
      JSON.stringify({ server: "fixture", tool: TOOL_NAME, result: sent }),
    );
    assertModernWire(fixture);
  }, 30_000);

  test("fresh fx ask keeps the text copy of a structured result too large to reach the model whole", async () => {
    fixture = startModernMcpHttpFixture("structured_duplicate_large");
    const root = createRoot("structured-duplicate-large", fixture, 5_000, true);
    gateway = startToolGateway("Structured large complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the duplicate fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    preserveHttpFailure("structured-duplicate-large", root, result, fixture, gateway);
    expect(JSON.parse(result.stdout).output).toContain("Structured large complete.");
    const sent = structuredDuplicateResult("structured_duplicate_large", `${MODERN_HTTP_TOOL_RESULT}:hello`)!;
    const deduped = JSON.stringify({
      server: "fixture",
      tool: TOOL_NAME,
      result: { content: [], structuredContent: sent.structuredContent, isError: false },
    });
    // Both saved and --no-save deduplicate the duplicate text copy and cut the same
    // full structured envelope head+tail to 16 KiB with identical preview bytes.
    expect(toolResultText(gateway.requests[2]!.body, "call_mcp")).toBe(cutModelEnvelope(deduped));
    assertModernWire(fixture);
  }, 30_000);

  test("fresh fx ask --no-save matches saved HTTP structured MCP views byte-for-byte", async () => {
    const stripPreview = (text: string) => {
      const startTagEnd = text.indexOf('">\n');
      const endTag = text.lastIndexOf("\n</tool_result_preview>\n");
      expect(startTagEnd).toBeGreaterThan(0);
      expect(endTag).toBeGreaterThan(startTagEnd);
      return text.slice(startTagEnd + 3, endTag);
    };

    for (const c of [
      { mode: "structured_only_40k" as const, expectCut: true, mustContain: ["HTTP_STRUCT_HEAD", "HTTP_STRUCT_TAIL"] },
      { mode: "structured_summary_40k" as const, expectCut: true, mustContain: ["Summary: HTTP structured payload attached.", "HTTP_SUM_HEAD", "HTTP_SUM_TAIL"] },
      { mode: "structured_only_small" as const, expectCut: false, mustContain: ['"structuredContent":{"echo":"'] },
    ]) {
      fixture = startModernMcpHttpFixture(c.mode);
      const savedRoot = createRoot(`http-parity-saved-${c.mode}`, fixture, 5_000, true);
      gateway = startToolGateway("HTTP saved ok.");
      const savedRes = await runFx(["ask", "--json", "--auto", "Call the HTTP structured fixture."], {
        cwd: savedRoot.workspace,
        env: fixtureEnv(savedRoot, gateway),
        timeoutMs: 20_000,
      });
      expect(savedRes.code).toBe(0);
      const savedOut = toolResultText(gateway.requests[2]!.body, "call_mcp");
      gateway.stop();

      const unsavedRoot = createRoot(`http-parity-unsaved-${c.mode}`, fixture, 5_000, true);
      gateway = startToolGateway("HTTP unsaved ok.");
      const unsavedRes = await runFx(["ask", "--json", "--auto", "--no-save", "Call the HTTP structured fixture."], {
        cwd: unsavedRoot.workspace,
        env: fixtureEnv(unsavedRoot, gateway),
        timeoutMs: 20_000,
      });
      expect(unsavedRes.code).toBe(0);
      const unsavedOut = toolResultText(gateway.requests[2]!.body, "call_mcp");
      gateway.stop();
      fixture.stop();
      fixture = null;
      gateway = null;

      expect(Buffer.byteLength(savedOut)).toBeLessThanOrEqual(16 * 1024);
      expect(Buffer.byteLength(unsavedOut)).toBeLessThanOrEqual(16 * 1024);
      for (const needle of c.mustContain) {
        expect(savedOut).toContain(needle);
        expect(unsavedOut).toContain(needle);
      }
      if (!c.expectCut) {
        expect(unsavedOut).toBe(savedOut);
      } else {
        expect(savedOut).toContain("<tool_result_preview handle=");
        expect(unsavedOut).toContain("<tool_result_preview stored_bytes=");
        expect(unsavedOut).not.toContain("<tool_result_handle>");
        expect(stripPreview(unsavedOut)).toBe(stripPreview(savedOut));
      }
    }
  }, 60_000);

  test.skipIf(!tmuxAvailable())(
    "the TUI resumes a modern HTTP operation after validated form elicitation",
    async () => {
      fixture = startModernMcpHttpFixture("mrtr_form");
      const root = createRoot("tui-mrtr-form", fixture);
      gateway = startToolGateway("HTTP form elicitation complete.");
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 110,
        height: 32,
        stderrPath,
        env: fixtureEnv(root, gateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the HTTP MCP fixture.");
      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("Current values:", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("HTTP form elicitation complete.", 20_000);

      const calls = fixture.requests.filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls).toHaveLength(2);
      expect(calls[1]?.message.id).not.toBe(calls[0]?.message.id);
      expect(calls[1]?.message.params?.name).toBe(calls[0]?.message.params?.name);
      expect(calls[1]?.message.params?.arguments).toEqual(
        calls[0]?.message.params?.arguments,
      );
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: { action: "accept", content: { confirmed: true } },
      });
      expect(calls[1]?.message.params?.requestState).toBe("http-opaque");
      expect(calls[0]?.message.params?._meta?.[
        "io.modelcontextprotocol/clientCapabilities"
      ]).toEqual({ elicitation: { form: {}, url: {} } });
      expect(calls[1]?.message.params?._meta?.[
        "io.modelcontextprotocol/clientCapabilities"
      ]).toEqual({ elicitation: { form: {}, url: {} } });
      expect(gateway.requests[2]?.body).toContain(
        "HTTP continued after elicitation",
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI gives an HTTP round's keys and requestState back as the server wrote them",
    async () => {
      fixture = startModernMcpHttpFixture("mrtr_raw", undefined, 0, [{ requests: rawRequests(RAW_KEYS), state: RAW_STATE }]);
      const root = createRoot("tui-mrtr-raw", fixture);
      gateway = startToolGateway("HTTP raw round complete.");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 40,
        env: fixtureEnv(root, gateway),
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("Call the HTTP MCP fixture.");
      for (const field of ["f1", "f2", "f3"]) {
        await tui.waitForText(`requests ${field}`, 20_000);
        await tui.sendKeys("1");
        await tui.waitForText(`- ${field}: true`, 20_000);
        await tui.sendKeys("1");
      }
      await tui.waitForText("HTTP raw round complete.", 20_000);
      expect(fixture.rawCalls).toHaveLength(2);
      expectRawRetry(fixture.rawCalls[1], RAW_KEYS, ["f1", "f2", "f3"].map((field) => RAW_ANSWER.accept(field)), RAW_STATE);
    },
    60_000,
  );

  test("mixed SSE delimiters complete across chunks without waiting for EOF", async () => {
    fixture = startModernMcpHttpFixture("sse_mixed_delimiters");
    const root = createRoot("mixed-sse-delimiters", fixture, 1_000);
    gateway = startToolGateway("Mixed SSE delimiters complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the mixed SSE fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Mixed SSE delimiters complete.",
    );
    expect(gateway.requests[2]?.body).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:hello`,
    );
    const deadline = Date.now() + 5_000;
    while (fixture.cancelledCalls === 0 && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledCalls).toBe(1);
  }, 30_000);

  test("environment-backed headers and bearer references reach modern HTTP", async () => {
    fixture = startModernMcpHttpFixture("json");
    const root = createRoot("environment-headers", fixture);
    writeFileSync(
      join(root.home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "http",
            url: fixture.url,
            header_env: { "X-Workspace": "MCP_WORKSPACE" },
            bearer_token_env: "MCP_BEARER_TOKEN",
          },
        },
      }),
    );
    gateway = startToolGateway("Environment-backed MCP complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the environment-backed fixture."],
      {
        cwd: root.workspace,
        env: {
          ...fixtureEnv(root, gateway),
          MCP_WORKSPACE: "environment-workspace",
          MCP_BEARER_TOKEN: "environment-bearer-secret",
        },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    // Every request carries the headers, the listen for list changes too.
    expect(fixture.requests.map((entry) => entry.message.method).filter((method) => method !== "subscriptions/listen")).toEqual([
      "server/discover",
      "tools/list",
      "tools/call",
    ]);
    for (const request of fixture.requests) {
      expect(request.headers["x-workspace"]).toBe("environment-workspace");
      expect(request.headers.authorization).toBe(
        "Bearer environment-bearer-secret",
      );
    }
    expect(result.stdout).not.toContain("environment-bearer-secret");
    expect(result.stderr).not.toContain("environment-bearer-secret");
    expect(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8")).not
      .toContain("environment-bearer-secret");
  }, 30_000);

  test("workspace MCP expands static HTTP headers without changing profile syntax", async () => {
    fixture = startModernMcpHttpFixture("json");
    const root = createRoot("workspace-expanded-headers", fixture);
    writeFileSync(
      join(root.home, ".fx", "mcp.json"),
      JSON.stringify({ mcp: {} }),
    );
    writeFileSync(
      join(root.workspace, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          fixture: {
            type: "http",
            url: fixture.url,
            headers: {
              Authorization: "Bearer ${WORKSPACE_HTTP_TOKEN}",
              "X-Workspace": "${WORKSPACE_HTTP_NAME:-project-default}",
            },
          },
        },
      }),
    );
    gateway = startToolGateway("Workspace-expanded HTTP MCP complete.");
    const env = {
      ...fixtureEnv(root, gateway),
      WORKSPACE_HTTP_TOKEN: "workspace-http-secret",
    };
    const trusted = await runFx(
      ["mcp", "approve", "fixture"],
      { cwd: root.workspace, env },
    );
    expect(trusted.code).toBe(0);

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the workspace HTTP fixture."],
      {
        cwd: root.workspace,
        env,
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    // Every request carries the headers, the listen for list changes too.
    expect(fixture.requests.map((entry) => entry.message.method).filter((method) => method !== "subscriptions/listen")).toEqual([
      "server/discover",
      "tools/list",
      "tools/call",
    ]);
    for (const request of fixture.requests) {
      expect(request.headers.authorization).toBe("Bearer workspace-http-secret");
      expect(request.headers["x-workspace"]).toBe("project-default");
    }
    expect(result.stdout).not.toContain("workspace-http-secret");
    expect(result.stderr).not.toContain("workspace-http-secret");
  }, 30_000);

  test("modern HTTP excludes tools with invalid header projection schemas", async () => {
    fixture = startModernMcpHttpFixture("invalid_header_schema");
    const root = createRoot("invalid-header-schema", fixture);
    gateway = startFakeGateway([
      fakeGatewayToolCall("inspect_invalid_schema", "toolbox", { search: "echo" }),
      fakeGatewayFinalText("Invalid modern schema isolated."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Do not call the invalid tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(gateway.requests.every((request) => !request.body.includes(TOOL_NAME)))
      .toBe(true);
    expect(fixture.requests.map((entry) => entry.message.method).filter((method) => method !== "subscriptions/listen")).toEqual([
      "server/discover",
      "tools/list",
    ]);
  }, 30_000);

  test("an HTTP server that loses two calls in a row is started again, and the third call works", async () => {
    const lostArgument = "lost-call-argument-text";
    const bearerToken = "lost-restart-bearer-secret";
    fixture = startModernMcpHttpFixture("json", undefined, 2);
    const root = createRoot("lost-restart", fixture);
    writeFileSync(
      join(root.home, ".fx", "mcp.json"),
      JSON.stringify({
        mcp: {
          fixture: {
            type: "http",
            url: fixture.url,
            bearer_token_env: "MCP_LOST_RESTART_BEARER",
          },
        },
      }),
    );
    gateway = startFakeGateway([
      fakeGatewayToolCall("lost_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("lost_call_1", "toolbox", { run: TOOL_NAME, arguments: { text: lostArgument } }),
      fakeGatewayToolCall("lost_call_2", "toolbox", { run: TOOL_NAME, arguments: { text: lostArgument } }),
      fakeGatewayToolCall("lost_call_3", "toolbox", { run: TOOL_NAME, arguments: { text: "after-restart-argument" } }),
      fakeGatewayFinalText("LOST_CALLS_RESTARTED"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the echo tool three times."],
      {
        cwd: root.workspace,
        env: { ...fixtureEnv(root, gateway), MCP_LOST_RESTART_BEARER: bearerToken },
        timeoutMs: 30_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("LOST_CALLS_RESTARTED");
    expect(toolResultText(gateway.requests[2]!.body, "lost_call_1", "error-text")).toContain("the server went away");
    expect(toolResultText(gateway.requests[3]!.body, "lost_call_2", "error-text")).toContain("the server went away");
    expect(toolResultText(gateway.requests[4]!.body, "lost_call_3")).toContain(MODERN_HTTP_TOOL_RESULT);
    // The second detection comes after the second broken call, and call 3 goes out after it.
    expect(
      fixture.requests
        .map((entry) => entry.message.method)
        .filter((method) => method === "server/discover" || method === "tools/call"),
    ).toEqual(["server/discover", "tools/call", "tools/call", "server/discover", "tools/call"]);
    expect(fixture.brokenCalls).toBe(2);
    for (const request of fixture.requests) {
      expect(request.headers.authorization).toBe(`Bearer ${bearerToken}`);
    }

    const trace = readFileSync(root.traceLogPath, "utf8");
    expect(
      trace
        .split("\n")
        .filter((line) => line.includes("MCP call lost"))
        .map((line) => line.slice(line.indexOf("MCP call lost"))),
    ).toEqual([
      "MCP call lost server=fixture transport=http why=stream_ended protocol=2026-07-28 status=200 restarted=false",
      "MCP call lost server=fixture transport=http why=stream_ended protocol=2026-07-28 status=200 restarted=true",
    ]);
    expect(trace).not.toContain("why=unknown");
    expect(trace).not.toContain(bearerToken);
    expect(trace).not.toContain(lostArgument);
    expect(trace).not.toContain("after-restart-argument");
    expect(result.stdout).not.toContain(bearerToken);
    expect(result.stderr).not.toContain(bearerToken);
  }, 60_000);

  test("matching final SSE response closes a held-open response body", async () => {
    fixture = startModernMcpHttpFixture("held_open_final");
    const root = createRoot("held-open-final", fixture, 1_000);
    gateway = startToolGateway("Held-open SSE complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the held-open HTTP fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Held-open SSE complete.",
    );
    expect(gateway.requests[2]?.body).toContain(
      `${MODERN_HTTP_TOOL_RESULT}:hello`,
    );
    assertModernWire(fixture);
    const deadline = Date.now() + 5_000;
    while (fixture.cancelledCalls === 0 && Date.now() < deadline) {
      await Bun.sleep(25);
    }
    expect(fixture.cancelledCalls).toBe(1);
  }, 30_000);

  test("fx closes a held-open SSE response once its answer arrives", async () => {
    const heldOpen = startModernMcpHttpFixture("held_open_final");
    fixture = heldOpen;
    const root = createRoot("held-open-final-v2", heldOpen, 1_000);
    // While the model answers, fx still runs and holds the tool's result: the
    // stream the server never ended must be closed by then, not at exit.
    let closedWhileRunning = -1;
    gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
      async () => {
        await Bun.sleep(300);
        closedWhileRunning = heldOpen.cancelledCalls;
        return fakeGatewayFinalText("Held-open SSE complete.");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the held-open HTTP fixture."],
      {
        cwd: root.workspace,
        env: { ...fixtureEnv(root, gateway) },
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Held-open SSE complete.");
    expect(heldOpen.requests.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
    expect(closedWhileRunning).toBe(1);
  }, 30_000);

  test.skipIf(!tmuxAvailable())(
    "TUI cancellation closes the in-flight HTTP response",
    async () => {
      fixture = startModernMcpHttpFixture("stall_call");
      const root = createRoot("cancel", fixture, 30_000);
      gateway = startToolGateway("Cancelled HTTP MCP complete.");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        env: fixtureEnv(root, gateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the stalled HTTP fixture.");
      const callDeadline = Date.now() + 15_000;
      while (
        !fixture.requests.some((entry) => entry.message.method === "tools/call") &&
        Date.now() < callDeadline
      ) {
        await Bun.sleep(25);
      }
      expect(
        fixture.requests.some((entry) => entry.message.method === "tools/call"),
      ).toBe(true);

      await tui.sendInterruptEscapePair(10_000);
      await tui.waitForText(`Cancelled using ${TOOL_ROW}`, 10_000);
      const cancelDeadline = Date.now() + 5_000;
      while (fixture.cancelledCalls === 0 && Date.now() < cancelDeadline) {
        await Bun.sleep(25);
      }
      expect(fixture.cancelledCalls).toBe(1);
    },
    40_000,
  );

});

describe("MCP HTTP idle pool flush on reset", () => {
  type Sock = { write(d: string | Buffer): unknown; destroy(): void };
  let srv: ReturnType<typeof createServer> | null = null;
  const open = new Map<number, Sock>(), marker = "lost-marker-secret-value", gwOpts = { models: [{ id: MODEL, type: "language" as const, tags: ["tool-use" as const] }] };
  const emptySse = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n";
  const replyJson = (s: Sock, obj: unknown) => { const b = Buffer.from(JSON.stringify(obj)); s.write(`HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${b.length}\r\nConnection: keep-alive\r\n\r\n`); s.write(b); };
  const idxOf = (arr: string[], suffix: string) => arr.map((x, i) => (x.endsWith(suffix) ? i : -1)).filter((i) => i >= 0);
  afterEach(async () => { for (const s of open.values()) s.destroy(); open.clear(); if (srv) { const a = srv; srv = null; await new Promise<void>((r) => a.close(() => r())); } });
  const startRawMcp = async (onCall: (s: Sock, id: number) => void) => {
    let nextId = 0;
    const closed = new Map<number, Promise<void>>(), events: string[] = [], reqs: Array<{ id: number; method: string }> = [];
    srv = createServer((s) => {
      const id = ++nextId; open.set(id, s); events.push(`open:${id}`);
      closed.set(id, new Promise<void>((res) => { const d = () => { if (open.delete(id)) { events.push(`close:${id}`); res(); } }; s.once("end", d); s.once("close", d); }));
      s.on("error", () => {}); let buf = Buffer.alloc(0);
      s.on("data", (chunk) => {
        buf = Buffer.concat([buf, chunk]);
        for (;;) {
          const he = buf.indexOf("\r\n\r\n"); if (he < 0) return;
          const cl = Number(/^content-length:\s*(\d+)\s*$/im.exec(buf.subarray(0, he).toString("utf8"))?.[1] ?? 0);
          if (cl === 0) { buf = buf.subarray(he + 4); continue; } else if (buf.length < he + 4 + cl) return;
          const msg = JSON.parse(buf.subarray(he + 4, he + 4 + cl).toString("utf8")) as { id: number; method: string };
          buf = buf.subarray(he + 4 + cl); reqs.push({ id, method: msg.method }); events.push(`req:${id}:${msg.method}`);
          if (msg.method === "server/discover") replyJson(s, { jsonrpc: "2.0", id: msg.id, result: { resultType: "complete", supportedVersions: [MODERN_MCP_VERSION], capabilities: { tools: {} } } });
          else if (msg.method === "tools/list") replyJson(s, {
            jsonrpc: "2.0", id: msg.id, result: { resultType: "complete", tools: [{ name: "echo", description: "Echo", inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] } }], ttlMs: 60_000, cacheScope: "public" } });
          else if (msg.method === "tools/call") onCall(s, msg.id);
          else replyJson(s, { jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
        }
      });
    });
    await new Promise<void>((r) => srv!.listen(0, "127.0.0.1", r));
    const waitClosed = (ids: Set<number>) => {
      let t: ReturnType<typeof setTimeout>;
      const lim = new Promise<never>((_, rej) => { t = setTimeout(() => rej(new Error("pre-reset idle socket stayed open")), 2_000); });
      return Promise.race([Promise.all([...ids].map((id) => closed.get(id)!)), lim]).then(() => null, (e: Error) => e).finally(() => clearTimeout(t));
    };
    const assertReset = (preIds: Set<number>, reqIdx: number, evIdx: number) => {
      const maxPre = Math.max(...preIds), post = reqs.slice(reqIdx + 1), discEv = events.findIndex((e, i) => i > evIdx && e.endsWith(":server/discover"));
      expect(post.some((r) => r.method === "server/discover") && post.every((r) => r.id > maxPre)).toBe(true);
      expect(discEv).toBeGreaterThan(evIdx);
      for (const id of preIds) { const ci = events.indexOf(`close:${id}`); expect(ci >= 0 && ci < discEv).toBe(true); }
    };
    const run = async (label: string, prompt: string, fail: () => Error | null, traceOnly: string[]) => {
      const root = createRoot(label, { url: `http://127.0.0.1:${(srv!.address() as AddressInfo).port}/mcp` });
      const res = await runFx(["ask", "--json", "--auto", "--no-save", prompt], { cwd: root.workspace, env: { ...fixtureEnv(root, gateway!), FX_TRACE_SCOPES: "mcp,net" }, timeoutMs: 30_000 });
      if (fail() || res.code !== 0) throw new Error(`code=${res.code} err=${fail()?.message} trace=${root.traceLogPath} stderr=${JSON.stringify(res.stderr)}`);
      const trace = readFileSync(root.traceLogPath, "utf8");
      for (const bad of ["fake-mcp-http-key", marker, "why=unknown", ...traceOnly]) expect(trace).not.toContain(bad);
      for (const text of [res.stdout, res.stderr]) for (const bad of ["fake-mcp-http-key", marker]) expect(text).not.toContain(bad);
      return { res, trace, lines: trace.split("\n") };
    };
    return { events, reqs, waitClosed, assertReset, run, snapshot: () => new Set([...reqs.map((r) => r.id), ...open.keys()]) };
  };

  test("closes pooled keep-alive socket on double-loss reset before reopening", async () => {
    let calls = 0, closeErr: Error | null = null, preIds = new Set<number>();
    const mcp = await startRawMcp((s, id) => (++calls <= 2 ? s.write(emptySse) : replyJson(s, { jsonrpc: "2.0", id, result: { resultType: "complete", content: [{ type: "text", text: "fresh-ok" }] } })));
    gateway = startFakeGateway([
      fakeGatewayToolCall("c0", "toolbox", { open: TOOL_NAME }), fakeGatewayToolCall("c1", "toolbox", { run: TOOL_NAME, arguments: { text: marker } }),
      fakeGatewayToolCall("c2", "toolbox", { run: TOOL_NAME, arguments: { text: marker } }),
      async () => {
        preIds = mcp.snapshot();
        const lostIdx = mcp.reqs.map((r, i) => (r.method === "tools/call" ? i : -1)).filter((i) => i >= 0);
        closeErr = lostIdx.length !== 2 || lostIdx.some((i) => !mcp.reqs.slice(0, i).some((r) => r.id === mcp.reqs[i]!.id))
          ? new Error(`expected 2 reused-socket lost calls: ${JSON.stringify(mcp.reqs)}`) : await mcp.waitClosed(preIds);
        return fakeGatewayToolCall("c3", "toolbox", { run: TOOL_NAME, arguments: { text: "after-reset" } });
      },
      fakeGatewayFinalText("done"),
    ], gwOpts);
    const { res, lines } = await mcp.run("reset-flush", "Call echo three times.", () => closeErr, ["after-reset"]);
    expect({ out: JSON.parse(res.stdout).output, c3: toolResultText(gateway.requests[4]!.body, "c3") }).toEqual({ out: expect.stringContaining("done"), c3: expect.stringContaining("fresh-ok") });
    const callReqs = mcp.reqs.map((r, i) => (r.method === "tools/call" ? i : -1)).filter((i) => i >= 0);
    expect(callReqs).toHaveLength(3);
    mcp.assertReset(preIds, callReqs[1]!, idxOf(mcp.events, ":tools/call")[1]!);
    const pfx = "MCP call lost server=fixture transport=http why=stream_ended protocol=2026-07-28 status=200 restarted=";
    expect(lines.filter((l) => l.includes("MCP call lost")).map((l) => l.slice(l.indexOf("MCP call lost")))).toEqual([`${pfx}false`, `${pfx}true`]);
    // net logs omit peer addresses; socket-ID and close:<id> checks above prove the MCP socket reopened.
    expect(lines.slice(lines.findIndex((l) => l.includes("MCP call lost") && l.includes("restarted=true")) + 1).some((l) => l.includes("[net] connect fd=") && l.includes("event=done result=ok"))).toBe(true);
  }, 40_000);

  test("seeded HTTP call/loss sequence always flushes pooled sockets on reset", async () => {
    const kinds = ["ok", "sse_lost", "json_err", "eof"] as const;
    let x = 0x4d43500a >>> 0, seen = 0, lost = 0, fail: Error | null = null;
    const seq = Array.from({ length: 16 }, () => { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; return kinds[(x >>> 0) % 4]!; });
    const expectedResets = new Set<number>(), resets: Array<{ preIds: Set<number>; reqIdx: number; evIdx: number }> = [];
    seq.forEach((k, i) => { if (k === "sse_lost" || k === "eof") { if (++lost === 2) { expectedResets.add(i); lost = 0; } } else lost = 0; });
    const mcp = await startRawMcp((s, id) => {
      const i = seen++, k = seq[i]!;
      if (k === "ok") replyJson(s, { jsonrpc: "2.0", id, result: { resultType: "complete", content: [{ type: "text", text: `ok-${i}` }] } });
      else if (k === "sse_lost") s.write(emptySse);
      else if (k === "json_err") replyJson(s, { jsonrpc: "2.0", id, error: { code: -32000, message: `err-${i}` } });
      else s.destroy();
    });
    const turns = [fakeGatewayToolCall("c0", "toolbox", { open: TOOL_NAME })] as Parameters<typeof startFakeGateway>[0];
    for (let i = 0; i <= seq.length; i++) turns.push(async () => {
      if (i > 0 && expectedResets.has(i - 1) && !fail) {
        const preIds = mcp.snapshot();
        resets.push({ preIds, reqIdx: mcp.reqs.length - 1, evIdx: idxOf(mcp.events, ":tools/call")[i - 1]! });
        fail = await mcp.waitClosed(preIds);
      }
      return i < seq.length ? fakeGatewayToolCall(`f${i}`, "toolbox", { run: TOOL_NAME, arguments: { text: seq[i] === "ok" ? `fuzz-arg-${i}` : marker } }) : fakeGatewayFinalText("done");
    });
    gateway = startFakeGateway(turns, gwOpts);
    const { res, lines } = await mcp.run("reset-fuzz", "Run the echo sequence.", () => fail, ["fuzz-arg-"]);
    const lostLines = lines.filter((l) => l.includes("MCP call lost"));
    expect({ out: JSON.parse(res.stdout).output, seen, resets: resets.length, discovers: idxOf(mcp.events, ":server/discover").length, lost: lostLines.length, restarted: lostLines.filter((l) => l.includes("restarted=true")).length })
      .toEqual({ out: expect.stringContaining("done"), seen: 16, resets: expectedResets.size, discovers: 1 + expectedResets.size, lost: seq.filter((k) => k === "sse_lost" || k === "eof").length, restarted: expectedResets.size });
    for (const r of resets) mcp.assertReset(r.preIds, r.reqIdx, r.evIdx);
    seq.forEach((k, i) => { if (k === "ok") expect(toolResultText(gateway!.requests[i + 2]!.body, `f${i}`)).toContain(`ok-${i}`); });
  }, 40_000);
});
