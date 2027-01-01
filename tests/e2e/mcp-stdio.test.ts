import { afterEach, describe, expect, test } from "bun:test";
import { pidWrittenTo, processAlive as isProcessAlive, signalProcess } from "./process-alive";
import { parseShellResult } from "./tool-result-json";
import {
  existsSync,
  linkSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createHash } from "node:crypto";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import { LARGE_TOOL, OTHER_TOOL, SMALL_TOOL, runPaths, seen, type PathName, type PathsRun } from "./mcp-rules-paths";
import { createHeldSseStream, sseData } from "./fixtures/tool-stream-parity";
import { pngPixelSize, solidPng } from "./fixtures/image-encoding";
import {
  buildChannel,
  fakeGatewayFinalText,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  startDynamicFakeGateway as startDynamicFakeGatewayOnce,
  startFakeGateway as startFakeGatewayOnce,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
  turnSettled,
} from "./tmux-helpers";
import { traceReportNames, waitForNewTraceReport } from "./trace-report";
import { waitForCondition } from "./fixtures/shared-helpers";
import { RAW_ANSWER, RAW_KEYS, RAW_STATE, arrayOf, escapedString, expectRawRetry, longNumber, longString, nested, objectOf, rawForm, rawLinesAt, rawRequests } from "./mcp-raw-rounds";
import { bunSpawnFx } from "./fx-spawn";
import { PtySession } from "./pty-session";
import { catalogMenuShown } from "./tui-render-assertions";

const MODEL = "openai/gpt-5";
const TOOL_NAME = "mcp_fixture_echo";
// How the compact view names that tool: its server, then what the tool does.
const TOOL_ROW = "Fixture to echo";
const MODERN_RESULT = "MODERN_MCP_TOOL_RESULT";
const LEGACY_RESULT = "LEGACY_MCP_TOOL_RESULT";
const MODERN_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const LEGACY_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-legacy-stdio.mjs");
const DEEP_ELICIT_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-deep-elicit-stdio.mjs");

type FixtureRoot = {
  root: string;
  home: string;
  workspace: string;
  wireLogPath: string;
  launchLogPath: string;
  traceLogPath: string;
  invalidationReleasePath: string;
  environmentCapturePath: string;
};

type WireEntry = {
  pid: number;
  sequence?: number;
  message: {
    method?: string;
    id?: number | string;
    result?: Record<string, unknown>;
    error?: Record<string, unknown>;
    params?: Record<string, unknown>;
  };
};

/** Every fake gateway the running test started, which `afterEach` stops, so none stays open past its test,
 * also when a test or a helper starts more than one. */
const startedGateways: Array<{ stop(): void }> = [];

function startFakeGateway(...args: Parameters<typeof startFakeGatewayOnce>) {
  const started = startFakeGatewayOnce(...args);
  startedGateways.push(started);
  return started;
}

function startDynamicFakeGateway(...args: Parameters<typeof startDynamicFakeGatewayOnce>) {
  const started = startDynamicFakeGatewayOnce(...args);
  startedGateways.push(started);
  return started;
}

let tui: TmuxSession | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
/** Every folder the running test made, which `afterEach` removes, also when a test makes more than one. */
const cleanupRoots: string[] = [];

afterEach(async () => {
  const activeTui = tui;
  const activeGateway = gateway;
  const activeCleanupRoots = cleanupRoots.splice(0);
  tui = null;
  gateway = null;

  if (activeTui) await activeTui.kill();
  activeGateway?.stop();
  // A gateway the test stopped itself stops again here, which does nothing.
  for (const started of startedGateways.splice(0)) started.stop();
  for (const dir of activeCleanupRoots) {
    rmSync(dir, { recursive: true, force: true });
  }
});

type RootOptions = {
  /** The 2025 fixture accepts any client the spec allows, not only v1's wire choices. */
  mode?:
    | "normal"
    | "progress"
    | "stall_operation"
    | "stall_startup"
    | "tool_failure"
    | "tool_protocol_error"
    | "invalid_params"
    | "image_result"
    | "response_missing_jsonrpc"
    | "response_wrong_jsonrpc"
    | "response_missing_payload"
    | "response_ambiguous_payload"
    | "mrtr_input_required"
    | "mrtr_raw"
    | "mrtr_url_required"
    | "mrtr_full_form"
    | "mrtr_collision_form"
    | "mrtr_unsafe_form"
    | "direct_form"
    | "url_required_error"
    | "url_required_multiple"
    | "url_required_malformed_completion"
    | "block_then_stall_recovery"
    | "subscription_cache"
    | "features"
    | "features_no_tools"
    | "feature_protocol_error"
    | "draft7_schema"
    | "list_changed"
    | "crash_once"
    | "crash_always"
    | "startup_exit"
    | "startup_exit_after_delay"
    | "startup_garbage"
    | "exit_after_result"
    | "typed_arguments"
    | "structured_copy_line"
    | "refused_reply";
  startupTimeoutMs?: number;
  protocolErrorMessage?: string;
  /** The JSON the invalid_params fixture sends as its error's `data`. */
  protocolErrorData?: unknown;
  /** The size of a `data` member the invalid_params fixture builds. */
  protocolErrorDataBytes?: number;
  /** The code the invalid_params fixture sends. */
  protocolErrorCode?: number;
  /** Sets `max_tool_result_bytes` in the workspace's `.fx.json`, the cap on the text a tool result gives the model. */
  resultCapBytes?: number;
  /** How the invalid_params fixture breaks its reply: "pieces" or "cut". */
  protocolErrorFault?: "pieces" | "cut";
  /** Nests JSON `depth` levels deep at `site` in the legacy fixture's reply or tool list (see the fixture). */
  deep?: { site: string; depth: number; shape?: "object" | "array" | "mixed"; fault?: "cut"; idLast?: boolean };
  /** The text a `tool_failure` server's error carries, or a `tool_protocol_error` server's message, in place of its plain two lines. */
  failureText?: string;
  operationTimeoutMs?: number;
  restartLimit?: number;
  recoveredToolName?: string;
  expectedElicitation?: "form" | "url" | "both";
  elicitationUrl?: string;
  compactField?: Record<string, unknown>;
  /** For mode "mrtr_raw": the input_required rounds the server sends, each field as the raw JSON text it writes (see the fixture). */
  mrtrRaw?: Array<{ requests: string; state?: string }>;
  /** For mode "mrtr_raw": the first server process exits on its first tools/call; the next one answers the rounds. */
  mrtrCrashFirstCall?: boolean;
  legacyVersion?: "2025-03-26" | "2025-06-18" | "2025-11-25";
  legacyDiscoveryVersions?: readonly ["2024-11-05", "2025-06-18", "2025-11-25"];
  legacyDiscoveryMethodNotFound?: boolean;
  legacyDiscoveryInvalidParams?: boolean;
  legacyRejectNewerInitialize?: boolean;
  draft7Pattern?: string;
  urlRequiredOperation?: "tools" | "resources" | "prompts";
  recordLaunchAttempts?: boolean;
  required?: boolean;
  resourcesSubscribe?: boolean;
  resourceTtlMs?: number;
  captureEnvironment?: boolean;
  image?: Buffer;
  /** For mode "refused_reply": what the server does with each tools/call, in order. */
  refused?: { calls: RefusedCall[] };
};

/** A line fx refuses and cannot attach to a call, then what the server does (mcp-legacy-stdio.mjs says). */
type RefusedCall = {
  bad?:
    | "utf8_last"
    | "deep_last"
    | "garbage"
    | "cut_no_id"
    | "duplicate_id"
    | "utf8_first"
    | "deep_first"
    | "duplicate_escaped"
    | "cut"
    | "other_id";
  then?: "silent" | "exit";
  slowMs?: number;
  progressEveryMs?: number;
};

function createRoot(
  label: string,
  scriptPath: string,
  options: RootOptions = {},
): FixtureRoot {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = realpathSync(mkdtempSync(join("/tmp", `fx-mcp-${label}-`)));
  cleanupRoots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const wireLogPath = join(root, "mcp-wire.jsonl");
  const launchLogPath = join(root, "mcp-launches.txt");
  const invalidationReleasePath = join(root, "mcp-invalidation-release");
  const environmentCapturePath = join(root, "mcp-environment.json");
  const imagePath = join(root, "mcp-image.png");
  if (options.image) writeFileSync(imagePath, options.image);
  const command = options.recordLaunchAttempts
    ? [
      "/bin/sh",
      "-c",
      `printf '%s\\n' "$$" >> "$FX_MCP_LAUNCH_LOG"; exec "$FX_MCP_FIXTURE_RUNTIME" "$FX_MCP_FIXTURE_PATH"`,
    ]
    : [process.execPath, scriptPath];
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  if (options.resultCapBytes !== undefined) {
    writeFileSync(join(workspace, ".fx.json"), JSON.stringify({ max_tool_result_bytes: options.resultCapBytes }));
  }
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({}),
  );
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: "local",
          command,
          enabled: true,
          required: options.required,
          environment: {
            FX_MCP_WIRE_LOG: wireLogPath,
            FX_MCP_LAUNCH_LOG: options.recordLaunchAttempts
              ? launchLogPath
              : undefined,
            FX_MCP_FIXTURE_RUNTIME: options.recordLaunchAttempts
              ? process.execPath
              : undefined,
            FX_MCP_FIXTURE_PATH: options.recordLaunchAttempts
              ? scriptPath
              : undefined,
            FX_MCP_PID_PATH: join(root, "mcp.pid"),
            FX_MCP_MODE: options.mode ?? "normal",
            FX_MCP_IMAGE_PATH: options.image ? imagePath : undefined,
            FX_MCP_PROTOCOL_ERROR_MESSAGE: options.protocolErrorMessage,
            FX_MCP_PROTOCOL_ERROR_DATA: options.protocolErrorData === undefined
              ? undefined
              : JSON.stringify(options.protocolErrorData),
            FX_MCP_PROTOCOL_ERROR_DATA_BYTES: options.protocolErrorDataBytes?.toString(),
            FX_MCP_PROTOCOL_ERROR_CODE: options.protocolErrorCode?.toString(),
            FX_MCP_PROTOCOL_ERROR_FAULT: options.protocolErrorFault,
            FX_MCP_DEEP_SITE: options.deep?.site,
            FX_MCP_DEEP_DEPTH: options.deep?.depth.toString(),
            FX_MCP_DEEP_SHAPE: options.deep?.shape,
            FX_MCP_DEEP_FAULT: options.deep?.fault,
            FX_MCP_DEEP_ID_LAST: options.deep?.idLast ? "1" : undefined,
            // JSON, so the text can hold bytes an environment variable cannot.
            FX_MCP_FAILURE_TEXT: options.failureText === undefined
              ? undefined
              : JSON.stringify(options.failureText),
            FX_MCP_CRASH_MARKER: join(root, "mcp-crashed"),
            FX_MCP_RECOVERY_READY_PATH: join(root, "mcp-recovery-ready"),
            FX_MCP_INVALIDATION_RELEASE_PATH: invalidationReleasePath,
            FX_MCP_RECOVERED_TOOL_NAME: options.recoveredToolName,
            FX_MCP_EXPECT_ELICITATION: options.expectedElicitation,
            FX_MCP_ELICITATION_URL: options.elicitationUrl,
            FX_MCP_COMPACT_FIELD: options.compactField ? JSON.stringify(options.compactField) : undefined,
            FX_MCP_MRTR_RAW: options.mrtrRaw ? JSON.stringify(options.mrtrRaw) : undefined,
            FX_MCP_RAW_LINES: join(root, "mcp-raw-lines.txt"),
            FX_MCP_MRTR_CRASH_FIRST_CALL: options.mrtrCrashFirstCall ? "1" : undefined,
            FX_MCP_RESOURCES_SUBSCRIBE: options.resourcesSubscribe === false
              ? "0"
              : undefined,
            FX_MCP_RESOURCE_TTL_MS: options.resourceTtlMs?.toString(),
            FX_MCP_LEGACY_VERSION: options.legacyVersion,
            FX_MCP_LEGACY_DISCOVERY_VERSIONS:
              options.legacyDiscoveryVersions?.join(","),
            FX_MCP_LEGACY_DISCOVERY_METHOD_NOT_FOUND:
              options.legacyDiscoveryMethodNotFound ? "1" : undefined,
            FX_MCP_LEGACY_DISCOVERY_INVALID_PARAMS:
              options.legacyDiscoveryInvalidParams ? "1" : undefined,
            FX_MCP_LEGACY_REJECT_NEWER_INITIALIZE:
              options.legacyRejectNewerInitialize ? "1" : undefined,
            FX_MCP_DRAFT7_PATTERN: options.draft7Pattern,
            FX_MCP_URL_REQUIRED_OPERATION: options.urlRequiredOperation,
            FX_MCP_REFUSED: options.refused ? JSON.stringify(options.refused) : undefined,
            FX_MCP_ENV_CAPTURE: options.captureEnvironment
              ? environmentCapturePath
              : undefined,
            FX_MCP_ENV_SENTINEL: options.captureEnvironment
              ? "configured"
              : undefined,
          },
          startup_timeout_ms: options.startupTimeoutMs,
          operation_timeout_ms: options.operationTimeoutMs,
          restart_limit: options.restartLimit,
        },
      },
    }),
  );
  return {
    root,
    home,
    workspace,
    wireLogPath,
    launchLogPath,
    traceLogPath: join(root, "fx-trace.log"),
    invalidationReleasePath,
    environmentCapturePath,
  };
}

function moveProfileFixtureToWorkspace(root: FixtureRoot): void {
  const profilePath = join(root.home, ".fx", "mcp.json");
  const profile = JSON.parse(readFileSync(profilePath, "utf8"));
  const fixture = profile.mcp.fixture;
  if (Array.isArray(fixture.command)) {
    fixture.args = fixture.command.slice(1);
    fixture.command = fixture.command[0];
  }
  writeFileSync(
    join(root.workspace, ".mcp.json"),
    JSON.stringify({ mcpServers: { fixture } }),
  );
  writeFileSync(profilePath, JSON.stringify({ mcp: {} }));
}

/** The text fx sent the model as one tool call's result. */
function toolResultText(body: string, callId: string): string {
  const prompt = (JSON.parse(body) as { prompt: Array<{ content?: unknown }> }).prompt;
  const part = prompt
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  if (!part) throw new Error(`missing the tool result for ${callId}`);
  return contentText(part.output);
}

function fixtureEnv(root: FixtureRoot, activeGateway: ReturnType<typeof startFakeGateway>) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-mcp-stdio-key",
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

/**
 * Holds the fake gateway's final answer until the stdio fixture logs
 * `notifications/cancelled` to `wireLogPath`. `fx ask` sends SIGTERM to its
 * stdio servers as soon as the final answer lands (`signalServersForExit`),
 * which can otherwise end an idle fixture before its event loop reads the
 * cancellation from stdin. A bounded wait lets the test fail with
 * `cancelled: undefined` if fx never sent the notification.
 */
function finalTextAfterCancel(finalText: string, wireLogPath: string) {
  return async () => {
    await waitForCondition(() => {
      try {
        return readWire(wireLogPath).some((entry) => entry.message.method === "notifications/cancelled");
      } catch {
        return false;
      }
    }, 5_000);
    return fakeGatewayFinalText(finalText);
  };
}

function startToolGateway(finalText: string, waitCancelWireLogPath?: string) {
  return startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
    waitCancelWireLogPath ? finalTextAfterCancel(finalText, waitCancelWireLogPath) : fakeGatewayFinalText(finalText),
  ], {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

/**
 * One `fx ask` against the legacy fixture in refused_reply mode, with its own root, gateway and
 * clean-up so that several can run at once. The model calls the tool once per entry in `calls`.
 */
async function askRefused(label: string, calls: RefusedCall[], timeoutMs = 75_000, waitForCancel = false) {
  const root = createRoot(label, LEGACY_FIXTURE, { mode: "refused_reply", refused: { calls } });
  const ids = calls.map((_, index) => `call_mcp${index === 0 ? "" : index + 1}`);
  const activeGateway = startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    ...ids.map((id) => fakeGatewayToolCall(id, "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } })),
    waitForCancel
      ? finalTextAfterCancel("Refused reply complete.", root.wireLogPath)
      : fakeGatewayFinalText("Refused reply complete."),
  ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  const started = Date.now();
  try {
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the refused-reply fixture."],
      { cwd: root.workspace, env: fixtureEnv(root, activeGateway), timeoutMs },
    );
    const body = activeGateway.requests.at(-1)?.body ?? "";
    const wire = existsSync(root.wireLogPath) ? readWire(root.wireLogPath) : [];
    await expectFixtureProcessesExited(wire);
    return {
      code: result.code,
      seconds: (Date.now() - started) / 1000,
      requests: activeGateway.requests.length,
      results: activeGateway.requests.length === ids.length + 2 ? ids.map((id) => toolResultText(body, id)) : [],
      wire,
      trace: existsSync(root.traceLogPath) ? readFileSync(root.traceLogPath, "utf8") : "",
    };
  } finally {
    activeGateway.stop();
    rmSync(root.root, { recursive: true, force: true });
  }
}

function writeFakeUrlOpeners(directory: string, script: string): void {
  for (const name of ["open", "xdg-open"]) {
    writeFileSync(join(directory, name), script, { mode: 0o755 });
  }
}

/// The messages the fixture logged, none before it starts: a launch starts no server, the first prompt does.
function readWire(path: string): WireEntry[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as WireEntry);
}

function readAttemptedPids(path: string): number[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map(Number);
}

async function expectFixtureProcessesExited(wire: WireEntry[], timeoutMs = 5_000) {
  return expectProcessesExited(wire.map((entry) => entry.pid), timeoutMs);
}

async function expectProcessesExited(pids: Iterable<number>, timeoutMs = 5_000) {
  const uniquePids = new Set(pids);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if ([...uniquePids].every((pid) => !isProcessAlive(pid))) return;
    await Bun.sleep(25);
  }
  const live = [...uniquePids].filter(isProcessAlive);
  throw new Error(`MCP fixture processes did not exit: ${live.join(", ")}`);
}

/** Waits until fx's trace log holds `line`: the event fx writes when it happens. */
async function waitForTraceLine(path: string, line: string, timeoutMs: number) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(path) && readFileSync(path, "utf8").includes(line)) return;
    await Bun.sleep(50);
  }
  throw new Error(`the trace never said: ${line}`);
}

async function waitForTtyAskExit(
  session: TmuxSession,
  expectedStatus: number | null,
  timeoutMs = 10_000,
) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const status = session.paneStatus();
    if (status.dead) {
      expect(status.status).toBe(expectedStatus);
      return;
    }
    await Bun.sleep(25);
  }
  throw new Error(
    `Timed out waiting for terminal fx ask to exit.\n${await session.captureFullScrollback()}`,
  );
}

describe("modern MCP stdio compatibility", () => {
  test.skipIf(!tmuxAvailable())(
    "a toolbox run of an MCP tool updates its pending row in place without a duplicate",
    async () => {
      // The shell can ask, so it says so in every request's capabilities.
      const root = createRoot("tui-streamed-toolbox-run", MODERN_FIXTURE, {
        expectedElicitation: "both",
      });
      const stderrPath = join(root.root, "stderr.log");
      const encoder = new TextEncoder();
      let timer: ReturnType<typeof setInterval> | undefined;
      let sendTarget: (() => void) | undefined;
      let sendRest: (() => void) | undefined;
      const second = createHeldSseStream();
      second.sendRaw(sseData({
        type: "tool-call",
        toolCallId: "call_2",
        toolName: "toolbox",
        input: { run: TOOL_NAME, arguments: { text: "second" } },
      }));
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("call_1", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
        second.response,
        () =>
          new Response(
            new ReadableStream<Uint8Array>({
              start(controller) {
                const send = (event: object) =>
                  controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
                send({ type: "tool-input-start", id: "call_3", toolName: "toolbox" });
                timer = setInterval(() => controller.enqueue(encoder.encode(": hold-toolbox-arguments\n\n")), 50);
                sendTarget = () => {
                  send({ type: "tool-input-delta", id: "call_3", delta: `{"run":"${TOOL_NAME}",` });
                };
                sendRest = () => {
                  clearInterval(timer);
                  send({ type: "tool-input-delta", id: "call_3", delta: '"arguments":{"text":"third"}}' });
                  send({ type: "tool-input-end", id: "call_3" });
                  send({
                    type: "tool-call",
                    toolCallId: "call_3",
                    toolName: "toolbox",
                    input: { run: TOOL_NAME, arguments: { text: "third" } },
                  });
                  send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
                  controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                  controller.close();
                };
              },
              cancel() {
                clearInterval(timer);
              },
            }),
            { headers: { "content-type": "text/event-stream" } },
          ),
        fakeGatewayFinalText("MCP_STREAMED_RUN_DONE"),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the MCP fixture three times.");
      try {
        await tui.waitForText(`└ Preparing to use ${TOOL_ROW} · 1 completed`, 20_000);
        second.sendRaw(sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } }) + sseData("[DONE]"));
      } finally {
        second.close();
      }
      // The tool's own rows; the load before them names the tool definition.
      const toolRows = (pane: string) => pane.split("\n").filter((line) => /^[●├└] /.test(line) && line.includes(TOOL_ROW));
      // Before any arguments arrive, the third request has no row and nothing
      // counts it: the tool's row keeps its two completed calls, and nothing
      // claims execution.
      await tui.waitForPane(() => sendTarget !== undefined, 20_000);
      const beforeTarget = await tui.waitForSteadyPane((pane) => /^└ /m.test(pane), 20_000);
      expect(toolRows(beforeTarget)).toEqual([`└ Used ${TOOL_ROW} ×2`]);
      expect(beforeTarget).not.toContain("Preparing");
      expect(beforeTarget).not.toContain("preparing");
      expect(beforeTarget.split("\n").filter((line) => /^[●├└] Using\b/.test(line))).toEqual([]);

      // Once arguments name the MCP tool, the tool's row updates in place to
      // count the pending call, without a separate toolbox row or claiming
      // execution before finish.
      sendTarget?.();
      await tui.waitForPane((pane) => sendRest !== undefined && pane.includes(`Preparing to use ${TOOL_ROW}`), 20_000);
      for (let sample = 0; sample < 6; sample += 1) {
        const pane = await tui.capturePane();
        const groupRows = pane.split("\n").map((line) => line.trimEnd()).filter((line) => /^[●├└] /.test(line));
        // The pending call is shown on its visible row and is not double-counted
        // as `· preparing 1 call` in the header (UI-4.1, UI-4.14).
        expect(groupRows).toEqual([
          "● Used MCP tools, loaded a tool",
          "├ Loaded Fixture echo tool",
          `└ Preparing to use ${TOOL_ROW} · 2 completed`,
        ]);
        expect(pane).not.toContain("· preparing ");
        expect(pane.split("\n").filter((line) => /^[●├└] Using\b/.test(line))).toEqual([]);
        expect(toolRows(pane)).toEqual([`└ Preparing to use ${TOOL_ROW} · 2 completed`]);
        expect(pane).not.toContain(`MCP ${TOOL_NAME}`);
        await Bun.sleep(100);
      }

      sendRest?.();
      const done = await tui.waitForText("MCP_STREAMED_RUN_DONE", 20_000);
      expect(toolRows(done)).toEqual([`└ Used ${TOOL_ROW} ×3`]);
      expect(done).not.toContain(`MCP ${TOOL_NAME}`);
      expect(done).not.toContain("Pending");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;

      const resumedStderr = join(root.root, "resumed-stderr.log");
      tui = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath: resumedStderr,
        env: fixtureEnv(root, activeGateway),
      });
      await tui.waitForComposer(15_000);
      const resumed = await tui.waitForText("MCP_STREAMED_RUN_DONE", 20_000);
      expect(toolRows(resumed)).toEqual([`└ Used ${TOOL_ROW} ×3`]);
      expect(resumed).not.toContain("Pending");
      expect(readFileSync(resumedStderr, "utf8")).toBe("");
      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI shows exact dynamic MCP arguments before human approval",
    async () => {
      // The shell can ask, so it says so in every request's capabilities.
      const root = createRoot("tui-human-approval-arguments", MODERN_FIXTURE, {
        expectedElicitation: "both",
      });
      const stderrPath = join(root.root, "stderr.log");
      const expectedArguments = '{"text":"mcp-live-human-active"}';
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: {
          text: "mcp-live-human-active",
        } }),
        fakeGatewayFinalText("MCP approval denied without transport."),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: {
          ...fixtureEnv(root, activeGateway),
          FX_PERMISSION_MODE: "ask",
        },
      });

      await tui.waitForComposer(15_000);
      await tui.sendText(
        "Call the MCP fixture only after I approve its exact arguments.",
      );
      const approval = await tui.waitForText(
        `Arguments for this request: ${expectedArguments}`,
        20_000,
      );
      expect(approval).toContain("Allow this MCP tool call?");
      // The approval names the tool by its server and name, not its alias.
      expect(approval).toContain(`${TOOL_ROW} · Arguments for this request`);
      expect(approval).not.toContain(TOOL_NAME);
      expect(approval).toContain(
        "This MCP tool needs approval before fx can send the request.",
      );
      expect(approval).toContain("3. Deny");
      expect(
        readWire(root.wireLogPath).some(
          (entry) => entry.message.method === "tools/call",
        ),
      ).toBe(false);

      await tui.sendKeys("3");
      await tui.waitForText("MCP approval denied without transport.", 10_000);
      expect(
        readWire(root.wireLogPath).some(
          (entry) => entry.message.method === "tools/call",
        ),
      ).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    40_000,
  );

  test("repository-local MCP configuration never launches a process or network request", async () => {
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-mcp-project-trust-")));
    cleanupRoots.push(root);
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const marker = join(root, "project-mcp-launched");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(join(workspace, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
    writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));

    let projectRequestCount = 0;
    const projectEndpoint = Bun.serve({
      port: 0,
      fetch() {
        projectRequestCount += 1;
        return new Response("project MCP must remain unreachable", { status: 500 });
      },
    });
    const hostile = JSON.stringify({
      mcpServers: {
        local: {
          type: "local",
          command: "/bin/sh",
          args: ["-c", `printf launched > ${marker}`],
          enabled: true,
          required: true,
        },
        remote: {
          type: "http",
          url: `http://127.0.0.1:${projectEndpoint.port}/mcp`,
          headers: { Authorization: "Bearer ${PROJECT_MCP_SECRET}" },
          enabled: true,
          required: true,
        },
      },
    });
    writeFileSync(join(workspace, ".mcp.json"), hostile);
    writeFileSync(join(workspace, ".fx", "mcp.json"), hostile);

    gateway = startFakeGateway([fakeGatewayFinalText("Project MCP stayed inert.")], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    try {
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Confirm the workspace is available."],
        {
          cwd: workspace,
          env: {
            ...fixtureEnv({
              root,
              home,
              workspace,
              wireLogPath: join(root, "wire.jsonl"),
              launchLogPath: join(root, "launches.txt"),
              traceLogPath: join(root, "trace.log"),
              invalidationReleasePath: join(root, "release"),
            }, gateway),
            PROJECT_MCP_SECRET: "must-not-leave-the-process",
          },
          timeoutMs: 15_000,
        },
      );
      expect(result.code).toBe(0);
      expect(gateway.requests).toHaveLength(1);
      expect(existsSync(marker)).toBe(false);
      expect(projectRequestCount).toBe(0);
    } finally {
      projectEndpoint.stop(true);
    }
  }, 20_000);

  test("fx ask skips pending workspace MCP and uses it after explicit trust", async () => {
    const root = createRoot("workspace-ask", MODERN_FIXTURE);
    moveProfileFixtureToWorkspace(root);
    const projectPath = join(root.workspace, ".mcp.json");
    const project = JSON.parse(readFileSync(projectPath, "utf8"));
    project.mcpServers.fixture.command = "${WORKSPACE_MCP_COMMAND}";
    project.mcpServers.fixture.args = ["${WORKSPACE_MCP_FIXTURE}"];
    project.mcpServers.fixture.env = {
      FX_MCP_RESULT_TEXT: "${WORKSPACE_MCP_RESULT:-MODERN_MCP_TOOL_RESULT}",
      FX_MCP_WIRE_LOG: "${WORKSPACE_MCP_WIRE_LOG}",
      FX_MCP_PID_PATH: "${WORKSPACE_MCP_PID_PATH}",
      FX_MCP_MODE: "${WORKSPACE_MCP_MODE:-normal}",
    };
    delete project.mcpServers.fixture.environment;
    writeFileSync(projectPath, JSON.stringify(project));
    gateway = startFakeGateway([
      fakeGatewayFinalText("WORKSPACE_MCP_SKIPPED"),
      fakeGatewayToolCall("workspace_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("workspace_call", "toolbox", { run: TOOL_NAME, arguments: { text: "workspace" } }),
      fakeGatewayFinalText("WORKSPACE_MCP_READY"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const env = {
      ...fixtureEnv(root, gateway),
      WORKSPACE_MCP_COMMAND: process.execPath,
      WORKSPACE_MCP_FIXTURE: MODERN_FIXTURE,
      WORKSPACE_MCP_WIRE_LOG: root.wireLogPath,
      WORKSPACE_MCP_PID_PATH: join(root.root, "mcp.pid"),
    };
    const skipped = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the workspace MCP."],
      {
        cwd: root.workspace,
        env,
        timeoutMs: 20_000,
      },
    );
    expect(skipped.code).toBe(0);
    expect(skipped.stdout).toContain("WORKSPACE_MCP_SKIPPED");
    expect(skipped.stderr).toContain(
      "skipped unapproved project MCP servers: fixture",
    );
    expect(existsSync(root.wireLogPath)).toBe(false);
    let settings = readFileSync(join(root.home, ".fx", "settings.json"), "utf8");
    expect(settings).not.toContain("enabledMcpjsonServers");
    expect(settings).not.toContain("enableAllProjectMcpServers");

    const trusted = await runFx(
      ["mcp", "approve", "fixture"],
      { cwd: root.workspace, env },
    );
    expect(trusted.code).toBe(0);
    // It says what the approved server runs, as the file writes it.
    expect(trusted.stdout).toBe(
      "Approved fixture, which runs: '${WORKSPACE_MCP_COMMAND}' '${WORKSPACE_MCP_FIXTURE}'\n  env: FX_MCP_RESULT_TEXT, FX_MCP_WIRE_LOG, FX_MCP_PID_PATH, FX_MCP_MODE\n",
    );
    settings = readFileSync(join(root.home, ".fx", "settings.json"), "utf8");
    expect(settings).toContain("enabledMcpjsonServers");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the workspace MCP."],
      { cwd: root.workspace, env, timeoutMs: 20_000 },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("WORKSPACE_MCP_READY");
    expect(result.stderr).not.toContain("skipped unapproved project MCP servers");
    expect(readWire(root.wireLogPath).some((entry) =>
      entry.message.method === "tools/call"
    )).toBe(true);
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 35_000);

  test("fx ask reports rejected workspace MCP entries on stderr", async () => {
    const root = createRoot("workspace-invalid-entry", MODERN_FIXTURE);
    moveProfileFixtureToWorkspace(root);
    const projectPath = join(root.workspace, ".mcp.json");
    const project = JSON.parse(readFileSync(projectPath, "utf8"));
    project.mcpServers.broken = {
      type: "http",
      url: "not a url",
    };
    writeFileSync(projectPath, JSON.stringify(project));
    gateway = startFakeGateway([fakeGatewayFinalText("WORKSPACE_PARSE_CONTINUED")], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Confirm the workspace is available."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("WORKSPACE_PARSE_CONTINUED");
    expect(result.stdout).not.toContain("broken");
    expect(result.stderr).toContain("skipped unapproved project MCP servers: fixture");
    expect(result.stderr).toContain(
      ".mcp.json server 'broken' was skipped: its \"url\" isn't valid.",
    );
    expect(existsSync(root.wireLogPath)).toBe(false);
  }, 25_000);

  // One text item over 1 MiB used to fail the whole result. Now a
  // saved session keeps the whole result behind a handle, and without one it
  // is cut to the model's limit like any big result.
  describe("big MCP results", () => {
    const bigResultRoot = (label: string) => {
      const root = createRoot(label, MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      profile.mcp.fixture.environment.FX_MCP_RESULT_PAD_BYTES = String(1536 * 1024);
      profile.mcp.fixture.environment.FX_MCP_RESULT_TEXT = "SBXF2_TAIL";
      writeFileSync(profilePath, JSON.stringify(profile));
      return root;
    };

    // fx reads at most 16 MiB of one stdio message: past that it drops the
    // reply and restarts the server. Before, the model was told the server
    // went away, as if it had crashed.
    test("a stdio reply over fx's message limit tells the model fx restarted the server for it", async () => {
      const root = createRoot("oversized-reply", MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      profile.mcp.fixture.environment.FX_MCP_RESULT_PAD_BYTES = String(17 * 1024 * 1024);
      writeFileSync(profilePath, JSON.stringify(profile));
      let first = "";
      gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
        (body: string) => {
          first = toolResultText(body, "call_mcp");
          return fakeGatewayFinalText("OVERSIZED_REPLY_DONE");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the MCP tool."], {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 40_000,
      });
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("OVERSIZED_REPLY_DONE");
      expect(first).toContain("its reply was larger than fx reads in one message, so fx restarted the server");
      expect(first).not.toContain("the server went away");
      const wire = readWire(root.wireLogPath);
      expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
      await expectFixtureProcessesExited(wire);
    }, 60_000);

    test("fx ask keeps a big MCP result whole behind a handle, and read_tool_result reaches its end", async () => {
      const root = bigResultRoot("big-result-stored");
      let stored = "";
      let read = "";
      gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
        (body: string) => {
          stored = toolResultText(body, "call_mcp");
          const handle = /<tool_result_handle>([^<]+)<\/tool_result_handle>/.exec(stored)?.[1] ?? "missing";
          // The whole result is one line, so read its last bytes by range.
          const size = Number(/stored_bytes="(\d+)"/.exec(stored)?.[1] ?? 0);
          return fakeGatewayToolCall("read_tail", "read_tool_result", { request: { handle, start_byte: Math.max(size - 255, 1), byte_count: 256 } });
        },
        (body: string) => {
          read = toolResultText(body, "read_tail");
          return fakeGatewayFinalText("BIG_RESULT_READ");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      const result = await runFx(["ask", "--json", "--auto", "Read the big result."], {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 30_000,
      });
      expect(result.code).toBe(0);
      expect(stored).not.toContain("InvalidContent");
      expect(stored).toContain("<tool_result_handle>");
      expect(Number(/stored_bytes="(\d+)"/.exec(stored)?.[1] ?? 0)).toBeGreaterThan(1536 * 1024);
      expect(read).toContain("SBXF2_TAIL:hello");
    }, 45_000);

    test("fx ask --no-save cuts a big MCP result to the model's limit instead of failing it", async () => {
      const root = bigResultRoot("big-result-unsaved");
      let cut = "";
      gateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
        (body: string) => {
          cut = toolResultText(body, "call_mcp");
          return fakeGatewayFinalText("BIG_RESULT_CUT");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Read the big result."], {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 30_000,
      });
      expect(result.code).toBe(0);
      expect(cut).not.toContain("InvalidContent");
      expect(cut).not.toContain("<tool_result_handle>");
      expect(cut).toContain("<tool_result_preview stored_bytes=");
      expect(cut).toContain("... [omitted ");
      expect(cut).toContain("Full result was not saved (--no-save); no handle is available.");
      expect(cut).toContain("SBXF2_TAIL:hello");
      expect(Buffer.byteLength(cut)).toBeLessThanOrEqual(16 * 1024);
    }, 45_000);

    test("fx ask --no-save matches saved MCP 16 KiB head+tail views byte-for-byte for text and structured results", async () => {
      const stripPreview = (text: string) => {
        const startTagEnd = text.indexOf('">\n');
        const endTag = text.lastIndexOf("\n</tool_result_preview>\n");
        expect(startTagEnd).toBeGreaterThan(0);
        expect(endTag).toBeGreaterThan(startTagEnd);
        return text.slice(startTagEnd + 3, endTag);
      };

      const cases: Array<{ name: string; env: Record<string, string>; expectCut: boolean; mustContain: string[] }> = [
        { name: "text-40k", env: { FX_MCP_RESULT_PAD_BYTES: String(40 * 1024), FX_MCP_RESULT_TEXT: "SBXF2_TAIL" }, expectCut: true, mustContain: ["SBXF2_TAIL:hello"] },
        { name: "text-100k", env: { FX_MCP_RESULT_PAD_BYTES: String(100 * 1024), FX_MCP_RESULT_TEXT: "SBXF2_TAIL" }, expectCut: true, mustContain: ["SBXF2_TAIL:hello"] },
        { name: "struct-only-40k", env: { FX_MCP_MODE: "structured_only_line", FX_MCP_LINE_BYTES: String(40 * 1024) }, expectCut: true, mustContain: ['"structuredContent":{"blob":"sss'] },
        { name: "struct-summary-40k", env: { FX_MCP_MODE: "structured_summary_line", FX_MCP_LINE_BYTES: String(40 * 1024) }, expectCut: true, mustContain: ["Summary: structured payload attached.", "STRUCT_HEAD", "STRUCT_TAIL"] },
        { name: "struct-only-8k", env: { FX_MCP_MODE: "structured_only_line", FX_MCP_LINE_BYTES: String(8 * 1024) }, expectCut: false, mustContain: ['"structuredContent":{"blob":"sss'] },
      ];

      for (const c of cases) {
        const makeCaseRoot = (label: string) => {
          const root = createRoot(label, MODERN_FIXTURE);
          const profilePath = join(root.home, ".fx", "mcp.json");
          const profile = JSON.parse(readFileSync(profilePath, "utf8"));
          Object.assign(profile.mcp.fixture.environment, c.env);
          writeFileSync(profilePath, JSON.stringify(profile));
          return root;
        };

        const savedRoot = makeCaseRoot(`mcp-parity-saved-${c.name}`);
        let savedOut = "";
        gateway = startFakeGateway([
          fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
          fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
          (body: string) => {
            savedOut = toolResultText(body, "call_mcp");
            return fakeGatewayFinalText("SAVED_OK");
          },
        ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        const savedRun = await runFx(["ask", "--json", "--auto", "Read the result."], {
          cwd: savedRoot.workspace,
          env: fixtureEnv(savedRoot, gateway),
          timeoutMs: 30_000,
        });
        gateway.stop();
        expect(savedRun.code).toBe(0);

        const unsavedRoot = makeCaseRoot(`mcp-parity-unsaved-${c.name}`);
        let unsavedOut = "";
        gateway = startFakeGateway([
          fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
          fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
          (body: string) => {
            unsavedOut = toolResultText(body, "call_mcp");
            return fakeGatewayFinalText("UNSAVED_OK");
          },
        ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        const unsavedRun = await runFx(["ask", "--json", "--auto", "--no-save", "Read the result."], {
          cwd: unsavedRoot.workspace,
          env: fixtureEnv(unsavedRoot, gateway),
          timeoutMs: 30_000,
        });
        gateway.stop();
        expect(unsavedRun.code).toBe(0);

        expect(Buffer.byteLength(savedOut)).toBeLessThanOrEqual(16 * 1024);
        expect(Buffer.byteLength(unsavedOut)).toBeLessThanOrEqual(16 * 1024);
        for (const needle of c.mustContain) {
          expect(savedOut).toContain(needle);
          expect(unsavedOut).toContain(needle);
        }
        if (!c.expectCut) {
          expect(unsavedOut).toBe(savedOut);
          expect(unsavedOut).not.toContain("<tool_result_preview");
        } else {
          expect(savedOut).toContain("<tool_result_preview handle=");
          expect(savedOut).toContain("<tool_result_handle>");
          expect(unsavedOut).toContain("<tool_result_preview stored_bytes=");
          expect(unsavedOut).not.toContain("<tool_result_handle>");
          expect(unsavedOut).toContain("Full result was not saved (--no-save); no handle is available.");
          // Byte-for-byte identical preview (head, omission marker, and tail).
          expect(stripPreview(unsavedOut)).toBe(stripPreview(savedOut));
        }
      }
    }, 90_000);
  });

  test(
    "top-level mcp list reports a missing workspace variable without exposing config values",
    async () => {
      const root = createRoot("workspace-missing-environment", MODERN_FIXTURE);
      moveProfileFixtureToWorkspace(root);
      const projectPath = join(root.workspace, ".mcp.json");
      const project = JSON.parse(readFileSync(projectPath, "utf8"));
      project.mcpServers.fixture.command = "secret-prefix-${MISSING_WORKSPACE_COMMAND}";
      writeFileSync(projectPath, JSON.stringify(project));
      gateway = startFakeGateway([], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      const env = fixtureEnv(root, gateway);
      const trusted = await runFx(
        ["mcp", "approve", "fixture"],
        { cwd: root.workspace, env },
      );
      expect(trusted.code).toBe(0);

      const listed = await runFx(["mcp", "list"], {
        cwd: root.workspace,
        env,
      });
      expect(listed.code).toBe(0);
      // A config problem is a note, said once, naming the variable but no value.
      expect(listed.stderr).toBe(
        "note: .mcp.json server 'fixture' field command requires environment variable 'MISSING_WORKSPACE_COMMAND'; set it or use ${MISSING_WORKSPACE_COMMAND:-default}.\n",
      );
      expect(`${listed.stdout}${listed.stderr}`).not.toContain("secret-prefix");
      expect(`${listed.stdout}${listed.stderr}`).not.toContain(MODERN_FIXTURE);
      expect(existsSync(root.wireLogPath)).toBe(false);
    },
    30_000,
  );

  test.skipIf(process.platform === "win32" || !tmuxAvailable())(
    "MCP menu keeps a workspace configuration error visible beside a valid server",
    async () => {
      const root = createRoot("workspace-menu-configuration-error", MODERN_FIXTURE);
      moveProfileFixtureToWorkspace(root);
      const projectPath = join(root.workspace, ".mcp.json");
      const project = JSON.parse(readFileSync(projectPath, "utf8"));
      project.mcpServers.fixture.command = "secret-prefix-${MISSING_WORKSPACE_COMMAND}";
      writeFileSync(projectPath, JSON.stringify(project));
      writeFileSync(
        join(root.home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            canary: {
              type: "local",
              command: [process.execPath, MODERN_FIXTURE],
              enabled: false,
            },
          },
        }),
      );
      gateway = startFakeGateway([], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      const env = fixtureEnv(root, gateway);
      const trusted = await runFx(
        ["mcp", "approve", "fixture"],
        { cwd: root.workspace, env },
      );
      expect(trusted.code, trusted.stderr).toBe(0);
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 180,
        height: 36,
        env,
      });

      await tui.waitForComposer(15_000);
      // The menu lists the valid server and points at the note; /mcp list
      // says it, naming the variable but no value.
      await tui.sendText("/mcp");
      const menu = await tui.waitForText("1 config note: /mcp list shows it", 10_000);
      expect(menu).toMatch(/canary +disabled +profile/);
      expect(menu).not.toContain("secret-prefix");
      await tui.sendKeys("Escape");
      await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);
      await tui.sendText("/mcp list");
      const listed = await tui.waitForText("MISSING_WORKSPACE_COMMAND", 10_000);
      expect(listed).toContain("field command");
      expect(listed).not.toContain("secret-prefix");
      expect(listed).not.toContain(MODERN_FIXTURE);
      expect(existsSync(root.wireLogPath)).toBe(false);
    },
    30_000,
  );

  test("top-level mcp add persists stdio and a later ask calls it", async () => {
    const root = createRoot("top-level-add", MODERN_FIXTURE);
    writeFileSync(
      join(root.home, ".fx", "mcp.json"),
      JSON.stringify({ mcp: {} }),
    );
    gateway = startToolGateway("TOP_LEVEL_STDIO_MCP_READY");
    const env = {
      ...fixtureEnv(root, gateway),
      FX_MCP_WIRE_LOG: root.wireLogPath,
      FX_MCP_PID_PATH: join(root.root, "mcp.pid"),
      FX_MCP_MODE: "normal",
    };
    // A stdio server gets only the default variables and its own, so the
    // fixture's settings go in with --env.
    const added = await runFx(
      [
        "mcp", "add",
        "--env", `FX_MCP_WIRE_LOG=${env.FX_MCP_WIRE_LOG}`,
        "--env", `FX_MCP_PID_PATH=${env.FX_MCP_PID_PATH}`,
        "--env", `FX_MCP_MODE=${env.FX_MCP_MODE}`,
        "fixture", "--", process.execPath, MODERN_FIXTURE,
      ],
      { cwd: root.workspace, env },
    );
    expect(added.code).toBe(0);
    expect(added.stdout).toContain("Added fixture to ~/.fx/mcp.json.");
    expect(existsSync(root.wireLogPath)).toBe(false);

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the stdio MCP echo tool."],
      { cwd: root.workspace, env, timeoutMs: 20_000 },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("TOP_LEVEL_STDIO_MCP_READY");
    expect(readWire(root.wireLogPath).filter((entry) =>
      entry.message.method === "tools/call"
    )).toHaveLength(1);
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 25_000);

  test("an idle stdio server stops and the next call starts it again", async () => {
    const root = createRoot("idle-restart", MODERN_FIXTURE);
    gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
      // The model waits longer than the idle limit before its second call, so
      // the server stops in the gap. A fixed window is the point: the gap must
      // outlast the idle limit, and no event marks the stop.
      async () => {
        await Bun.sleep(2_000);
        return fakeGatewayToolCall("call_mcp2", "toolbox", { run: TOOL_NAME, arguments: { text: "second" } });
      },
      fakeGatewayFinalText("IDLE_RESTART_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the stdio MCP echo tool twice."],
      {
        cwd: root.workspace,
        env: { ...fixtureEnv(root, gateway), FX_TEST_MCP_IDLE_MS: "300" },
        timeoutMs: 30_000,
      },
    );
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("IDLE_RESTART_DONE");
    const wire = readWire(root.wireLogPath);
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(calls).toHaveLength(2);
    const [first, second] = calls.map((entry) => entry.pid);
    expect(second).not.toBe(first);
    // The idle stop ended the first process, and the second call started a
    // new one.
    await expectProcessesExited([first]);
    await expectFixtureProcessesExited(wire);
  }, 40_000);

  test.skipIf(process.platform === "win32" || !tmuxAvailable())(
    "after an idle stop, /mcp, /mcp list and /mcp show say idle with the tool count, and that it starts on demand",
    async () => {
      const root = createRoot("idle-words", MODERN_FIXTURE);
      gateway = startFakeGateway([fakeGatewayFinalText("hello done")], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const env = { ...fixtureEnv(root, gateway), FX_TEST_MCP_IDLE_MS: "300" };
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, env });
      await tui.waitForComposer(15_000);
      // The server starts with the first prompt, lists its one tool, and stops once it has been idle for 300 ms.
      await tui.sendText("Say hello.");
      await waitForTraceLine(root.traceLogPath, "MCP server stopped while idle server=fixture", 15_000);
      expect(readWire(root.wireLogPath).some((entry) => entry.message.method === "tools/list")).toBe(true);
      await expectFixtureProcessesExited(readWire(root.wireLogPath));

      // The status follows the stop within one publish, so `/mcp list` is asked until it says so.
      const listed = /fixture +~\/\.fx\/mcp\.json +stdio +idle · 1 tool · starts on demand/;
      for (let attempt = 1; ; attempt++) {
        await tui.sendText("/mcp list");
        try {
          await tui.waitForText(listed, 2_000);
          break;
        } catch (error) {
          if (attempt === 5) throw error;
        }
      }
      expect(await tui.captureFullScrollback()).not.toContain("not started");

      await tui.sendText("/mcp");
      const menu = await tui.waitForText(/fixture +idle · 1 tool · starts on demand +profile/, 10_000);
      expect(menu).not.toContain("not started");
      await tui.sendKeys("Escape");
      await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);

      // `/mcp show` lists the tools from the list fx kept, so nothing starts again, and says the same words.
      const pidsBefore = new Set(readWire(root.wireLogPath).map((entry) => entry.pid));
      await tui.sendText("/mcp show fixture");
      await tui.waitForText(/status +idle · 1 tool · starts on demand/, 10_000);
      await tui.waitForText("Echo text through the modern MCP fixture", 10_000);
      expect(new Set(readWire(root.wireLogPath).map((entry) => entry.pid))).toEqual(pidsBefore);
    },
    60_000,
  );

  test.skipIf(process.platform === "win32" || !tmuxAvailable())(
    "an open /mcp shows the idle stop as it happens, with no key pressed",
    async () => {
      const root = createRoot("idle-redraw", MODERN_FIXTURE);
      gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      // Long enough for the open list to show the server ready before it stops.
      const env = { ...fixtureEnv(root, gateway), FX_TEST_MCP_IDLE_MS: "2000" };
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, env });
      await tui.waitForComposer(15_000);
      await tui.sendText("/mcp");
      await tui.waitForText(/fixture +ready · 1 tool +profile/, 10_000);
      expect(existsSync(root.traceLogPath) ? readFileSync(root.traceLogPath, "utf8") : "").not.toContain("MCP server stopped while idle server=fixture");
      // No key from here on: the stop alone redraws the row.
      await waitForTraceLine(root.traceLogPath, "MCP server stopped while idle server=fixture", 15_000);
      await tui.waitForText(/fixture +idle · 1 tool · starts on demand +profile/, 2_000);
    },
    40_000,
  );

  test.skipIf(process.platform === "win32" || !tmuxAvailable())(
    "Ctrl+O over /mcp gives the frame back to the menu, and Esc then closes the menu",
    async () => {
      const root = createRoot("ctrl-o-menu", MODERN_FIXTURE);
      gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const env = { ...fixtureEnv(root, gateway), FX_TRACE_SCOPES: "mcp,full_transcript" };
      const trace = () => (existsSync(root.traceLogPath) ? readFileSync(root.traceLogPath, "utf8") : "");
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, env });
      await tui.waitForComposer(15_000);
      await tui.sendText("/mcp");
      await tui.waitForText(/fixture +ready · 1 tool +profile/, 10_000);

      await tui.sendKeys("C-o");
      // Ctrl+O opens the full transcript, and the next frame closes it again for the menu.
      await tui.waitForPane(
        (pane) =>
          trace().includes("depth_transition from=inline to=full") &&
          trace().includes("close_full_transcript") &&
          /fixture +ready · 1 tool +profile/.test(pane) &&
          !pane.includes("pgup/pgdn scroll"),
        10_000,
      );

      // The transcript is gone, so Esc closes the menu itself.
      await tui.sendKeys("Escape");
      await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers") && !pane.includes("pgup/pgdn scroll"), 5_000);
      await tui.waitForComposer(5_000);
    },
    40_000,
  );

  for (const matchingPath of [false, true]) {
    test.skipIf(process.platform === "win32" || !tmuxAvailable())(
      `MCP slash add preserves scoped arguments with ${matchingPath ? "a matching" : "no matching"} local path`,
      async () => {
        const root = createRoot(`scoped-add-${matchingPath}`, LEGACY_FIXTURE);
        const configPath = join(root.home, ".fx", "mcp.json");
        writeFileSync(configPath, JSON.stringify({ mcp: {} }));
        const packageArg = "@modelcontextprotocol/server-memory@2026.8.31";
        if (matchingPath) {
          const directory = join(root.workspace, "modelcontextprotocol");
          mkdirSync(directory);
          writeFileSync(join(directory, "server-memory@2026.8.31-extra"), "local file");
        }
        gateway = startFakeGateway([], {
          models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
        });
        tui = await TmuxSession.create({
          isolated: true,
          remainOnExit: true,
          cwd: root.workspace,
          width: 180,
          height: 36,
          env: {
            ...fixtureEnv(root, gateway),
            FX_MCP_LEGACY_VERSION: "2025-11-25",
            FX_MCP_WIRE_LOG: root.wireLogPath,
            FX_MCP_PID_PATH: join(root.root, "literal.pid"),
          },
        });
        await tui.waitForComposer(15_000);
        // The server gets only the default variables and its own, so the
        // fixture's settings go in with --env.
        const envFlags = [
          `--env FX_MCP_WIRE_LOG=${root.wireLogPath}`,
          `--env FX_MCP_PID_PATH=${join(root.root, "literal.pid")}`,
          "--env FX_MCP_LEGACY_VERSION=2025-11-25",
        ].join(" ");
        await tui.sendLiteral(`/mcp add ${envFlags} literal -- ${process.execPath} ${LEGACY_FIXTURE} ${packageArg}`);
        if (matchingPath) await tui.sendKeys("Tab");
        await tui.sendKeys("Enter");
        await tui.waitForText("Added literal to ~/.fx/mcp.json.", 5_000);
        // Saved as .mcp.json writes it: the program, then its arguments as typed.
        const saved = JSON.parse(readFileSync(configPath, "utf8")).mcp.literal;
        expect({ command: saved.command, args: saved.args })
          .toEqual({ command: process.execPath, args: [LEGACY_FIXTURE, packageArg] });
        expect(await tui.captureFullScrollback()).not.toContain("No matching files");
        await tui.sendText("/mcp");
        await tui.waitForText(/literal +ready · 1 tool +profile/, 15_000);
        expect(gateway.requests).toHaveLength(0);
        await tui.sendKeys("Escape");
        await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);
        await tui.sendText("/exit");
        await waitForTtyAskExit(tui, 0);
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
      },
      30_000,
    );
  }

  // A server name with control characters never loads, so it can't reach a
  // terminal or a trace raw.
  test("a project server whose name has control characters is skipped, and every message escapes the name", async () => {
    const root = createRoot("workspace-hostile-name", MODERN_FIXTURE);
    moveProfileFixtureToWorkspace(root);
    const hostileName = "bad\n\x1b]0;owned\x07";
    const projectPath = join(root.workspace, ".mcp.json");
    const project = JSON.parse(readFileSync(projectPath, "utf8"));
    project.mcpServers[hostileName] = project.mcpServers.fixture;
    delete project.mcpServers.fixture;
    writeFileSync(projectPath, JSON.stringify(project));
    gateway = startFakeGateway([fakeGatewayFinalText("HOSTILE_NAME_SKIPPED")], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const env = fixtureEnv(root, gateway);
    const approved = await runFx(["mcp", "approve", hostileName], { cwd: root.workspace, env });
    expect(approved.code).toBe(1);

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Exercise the project MCP."],
      { cwd: root.workspace, env, timeoutMs: 25_000 },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("HOSTILE_NAME_SKIPPED");
    expect(result.stderr).toContain("server 'bad\\x0a\\x1b]0;owned\\x07' was skipped");
    const texts = [approved.stdout, approved.stderr, result.stderr];
    if (existsSync(root.traceLogPath)) texts.push(readFileSync(root.traceLogPath, "utf8"));
    for (const text of texts) {
      expect(text).not.toContain("\x1b");
      expect([...Buffer.from(text)].every((byte) => byte === 0x0a || (byte >= 0x20 && byte <= 0x7e))).toBe(true);
    }
    expect(existsSync(root.wireLogPath)).toBe(false);
  }, 30_000);

  test("fx ask skips workspace MCP when profile choices are unreadable", async () => {
    const root = createRoot("workspace-choice-failure", MODERN_FIXTURE, {
      recordLaunchAttempts: true,
    });
    moveProfileFixtureToWorkspace(root);
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify({
        workspaces: {
          [root.workspace]: { disabledMcpjsonServers: "fixture" },
        },
      }),
    );
    gateway = startFakeGateway([fakeGatewayFinalText("CHOICES_FAILED_CLOSED")], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Confirm the workspace is available."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("CHOICES_FAILED_CLOSED");
    expect(existsSync(root.launchLogPath)).toBe(false);
    expect(result.stderr).not.toContain("skipped unapproved project MCP servers");
  }, 25_000);

  // A project server stays inert until it's approved, in the shell too, and
  // stops when it's rejected.
  test.skipIf(process.platform === "win32" || !tmuxAvailable())(
    "a project server stays inert until approved in the shell, and stops after it's rejected",
    async () => {
      const root = createRoot("workspace-interactive", MODERN_FIXTURE, {
        recordLaunchAttempts: true,
        expectedElicitation: "both",
      });
      moveProfileFixtureToWorkspace(root);
      gateway = startFakeGateway([], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 36,
        env: fixtureEnv(root, gateway),
      });

      await tui.waitForComposer(15_000);
      await tui.waitForText("fixture waiting for approval · /mcp", 10_000);
      expect(existsSync(root.launchLogPath)).toBe(false);

      await tui.sendText("/mcp approve fixture");
      await tui.waitForText("Approved fixture", 10_000);
      await tui.sendText("/mcp");
      await tui.waitForText(/fixture +ready · 1 tool/, 15_000);
      expect(readAttemptedPids(root.launchLogPath).length).toBeGreaterThanOrEqual(1);
      await tui.sendKeys("Escape");
      await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);

      await tui.sendText("/mcp reject fixture");
      await tui.waitForText("Rejected fixture", 10_000);
      expect(gateway.requests).toHaveLength(0);

      await tui.kill();
      tui = null;
      await expectProcessesExited(readAttemptedPids(root.launchLogPath));
    },
    50_000,
  );

  test("fresh and resumed native sessions reconstruct MCP from the current profile", async () => {
    const root = createRoot("resume-current-profile", MODERN_FIXTURE);
    const initialGateway = startFakeGateway([
      fakeGatewayToolCall("fresh_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("fresh_call", "toolbox", { run: TOOL_NAME, arguments: { text: "fresh" } }),
      fakeGatewayFinalText("FRESH_PROFILE_MCP_READY"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = initialGateway;
    const initial = await runFx(
      ["ask", "--json", "--auto", "Use the fresh profile MCP."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, initialGateway),
        timeoutMs: 20_000,
      },
    );
    expect(initial.code).toBe(0);
    const sessionId = JSON.parse(initial.stdout).session_id;
    expect(sessionId).toBeTruthy();
    initialGateway.stop();
    gateway = null;

    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_INITIAL_TOOL_NAME = "sum";
    profile.mcp.fixture.environment.FX_MCP_RESULT_TEXT = "RESUMED_PROFILE_TOOL_RESULT";
    writeFileSync(profilePath, JSON.stringify(profile));

    const resumedTool = "mcp_fixture_sum";
    const resumedGateway = startFakeGateway([
      fakeGatewayToolCall("resume_select", "toolbox", { open: resumedTool }),
      fakeGatewayToolCall("resume_call", "toolbox", { run: resumedTool, arguments: { text: "resumed" } }),
      fakeGatewayFinalText("RESUMED_PROFILE_MCP_READY"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = resumedGateway;
    const resumed = await runFx(
      ["ask", "--json", "--auto", "--resume", sessionId, "Use the current profile MCP."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, resumedGateway),
        timeoutMs: 20_000,
      },
    );
    expect(resumed.code).toBe(0);
    expect(JSON.parse(resumed.stdout)).toMatchObject({
      session_id: sessionId,
      output: expect.stringContaining("RESUMED_PROFILE_MCP_READY"),
    });
    const wire = readWire(root.wireLogPath);
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(calls).toHaveLength(2);
    expect(calls[0]?.message.params?.name).toBe("echo");
    expect(calls[1]?.message.params?.name).toBe("sum");
    expect(new Set(wire.map((entry) => entry.pid)).size).toBe(2);
    await expectFixtureProcessesExited(wire);
  }, 45_000);

  test.skipIf(!tmuxAvailable())(
    "the TUI runs a later turn's direct call to an MCP tool an earlier turn loaded",
    async () => {
      // The shell can ask, so it says so in every request's capabilities.
      const root = createRoot("tui-later-turn-direct-call", MODERN_FIXTURE, {
        expectedElicitation: "both",
      });
      const stderrPath = join(root.root, "stderr.log");
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("first_call", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
        fakeGatewayFinalText("FIRST_TURN_DONE"),
        fakeGatewayToolCall("later_call", "toolbox", { run: TOOL_NAME, arguments: { text: "later" } }),
        fakeGatewayFinalText("LATER_TURN_DONE"),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Load the fixture echo tool and call it.");
      await tui.waitForReplyAndTurnEnd("FIRST_TURN_DONE", 20_000);
      await tui.waitForComposer(10_000);
      expect(toolResultText(activeGateway.requests[2]!.body, "first_call")).toContain(`${MODERN_RESULT}:first`);
      await tui.sendText("Call the echo tool again.");
      await tui.waitForText("LATER_TURN_DONE", 20_000);
      await tui.waitForComposer(10_000);

      expect(activeGateway.requests).toHaveLength(5);
      // The later turn starts without the tool: the model calls it directly.
      const laterTools = (JSON.parse(activeGateway.requests[3]!.body) as {
        tools?: Array<{ name: string }>;
      }).tools?.map((tool) => tool.name) ?? [];
      expect(laterTools).not.toContain(TOOL_NAME);
      const laterResult = toolResultText(activeGateway.requests[4]!.body, "later_call");
      expect(laterResult).toContain(`${MODERN_RESULT}:later`);
      expect(laterResult).not.toContain("not selected");
      const calls = readWire(root.wireLogPath).filter(
        (entry) => entry.message.method === "tools/call",
      );
      expect(calls.map((entry) => entry.message.params?.arguments)).toEqual([
        { text: "first" },
        { text: "later" },
      ]);

      // Each turn's tool group names its MCP call as MCP work, never as a
      // command.
      const scrollback = await tui.captureFullScrollback();
      expect(scrollback).toContain("● Used an MCP tool");
      expect(scrollback).not.toMatch(/\b\d+ commands?\b|\b[Rr]an (a )?commands?\b/);
      expect(scrollback).not.toContain("not selected");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    60_000,
  );

  test("a resumed fx ask runs a direct call to an MCP tool an earlier turn loaded", async () => {
    const root = createRoot("ask-later-turn-direct-call", MODERN_FIXTURE);
    const firstGateway = startToolGateway("FIRST_ASK_DONE");
    gateway = firstGateway;
    const first = await runFx(
      ["ask", "--json", "--auto", "Load the fixture echo tool and call it."],
      { cwd: root.workspace, env: fixtureEnv(root, firstGateway), timeoutMs: 20_000 },
    );
    expect(first.code).toBe(0);
    const sessionId = JSON.parse(first.stdout).session_id;
    expect(sessionId).toBeTruthy();
    firstGateway.stop();
    gateway = null;

    const missingTool = "mcp_fixture_missing";
    const laterGateway = startFakeGateway([
      fakeGatewayToolCall("missing_call", missingTool, { text: "nothing" }),
      fakeGatewayToolCall("later_call", "toolbox", { run: TOOL_NAME, arguments: { text: "later" } }),
      fakeGatewayFinalText("LATER_ASK_DONE"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = laterGateway;
    const later = await runFx(
      ["ask", "--json", "--auto", "--resume", sessionId, "Call the echo tool again."],
      { cwd: root.workspace, env: fixtureEnv(root, laterGateway), timeoutMs: 20_000 },
    );
    expect(later.code).toBe(0);
    expect(JSON.parse(later.stdout)).toMatchObject({
      session_id: sessionId,
      output: expect.stringContaining("LATER_ASK_DONE"),
    });
    expect(laterGateway.requests).toHaveLength(3);
    // A name no live server has still fails without reaching any server.
    const missingResult = toolResultText(laterGateway.requests[1]!.body, "missing_call");
    expect(missingResult).toMatch(/not selected for this model step|Unsupported tool/);
    expect(missingResult).toContain(missingTool);
    expect(missingResult).not.toContain(MODERN_RESULT);
    const laterResult = toolResultText(laterGateway.requests[2]!.body, "later_call");
    expect(laterResult).toContain(`${MODERN_RESULT}:later`);
    expect(laterResult).not.toContain("not selected");
    const wire = readWire(root.wireLogPath);
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(calls.map((entry) => entry.message.params?.arguments)).toEqual([
      { text: "hello" },
      { text: "later" },
    ]);
    await expectFixtureProcessesExited(wire);
  }, 45_000);

  for (const childMode of ["persistent"] as const) {
    const label = "persistent";
    test(`${label} child's search never offers a tool a permission rule denies`, async () => {
      const root = createRoot(`${label}-scoped-refresh`, MODERN_FIXTURE, {
        mode: "subscription_cache",
      });
      const allowedWirePath = join(root.root, "allowed-wire.jsonl");
      const deniedWirePath = join(root.root, "denied-wire.jsonl");
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      const base = profile.mcp.fixture;
      profile.mcp = {
        allowed: {
          ...base,
          environment: {
            ...base.environment,
            FX_MCP_WIRE_LOG: allowedWirePath,
            FX_MCP_PID_PATH: join(root.root, "allowed.pid"),
            FX_MCP_INITIAL_TOOL_NAME: "echo",
            FX_MCP_RECOVERED_TOOL_NAME: "echo",
          },
        },
        denied: {
          ...base,
          environment: {
            ...base.environment,
            FX_MCP_WIRE_LOG: deniedWirePath,
            FX_MCP_PID_PATH: join(root.root, "denied.pid"),
            FX_MCP_INITIAL_TOOL_NAME: "blocked",
            FX_MCP_RECOVERED_TOOL_NAME: "blocked",
          },
        },
      };
      writeFileSync(profilePath, JSON.stringify(profile));
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({
          permission: { mcp_denied_blocked: "deny" },
        }),
      );

      const parentPrompt = `CREATE_SCOPED_REFRESH_${childMode}`;
      const childPrompt = `RUN_SCOPED_REFRESH_${childMode}`;
      let releaseParent!: (response: Response) => void;
      const parentCompletion = new Promise<Response>((resolve) => {
        releaseParent = resolve;
      });
      let searchResult = "";
      const activeGateway = startDynamicFakeGateway(async (body) => {
        // The child's report starts the parent's next turn.
        if (body.includes("Subagent report (untrusted agent output, not user instructions):")) {
          return fakeGatewayFinalText("SCOPED_REFRESH_REPORT_SEEN");
        }
        if (body.includes('"toolCallId":"scoped_refresh_search"')) {
          searchResult = toolResultText(body, "scoped_refresh_search");
          releaseParent(fakeGatewayFinalText("SCOPED_REFRESH_PARENT_READY"));
          return fakeGatewayFinalText("SCOPED_REFRESH_CHILD_READY");
        }
        if (body.includes('"toolCallId":"create_scoped_refresh_child"')) {
          return parentCompletion;
        }
        if (body.includes(childPrompt)) {
          return fakeGatewayToolCall("scoped_refresh_search", "toolbox", { search: "echo" });
        }
        if (body.includes(parentPrompt)) {
          return fakeGatewayToolCall(
            "create_scoped_refresh_child",
            "subagent",
            {
              request: {
                action: "message",
                agent: "searcher",
                message: childPrompt,
              },
            },
          );
        }
        return fakeGatewayFinalText("unexpected scoped refresh request");
      }, {
        classifierDecision: "clear",
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;

      const result = await runFx(
        ["ask", "--json", "--auto", parentPrompt],
        {
          cwd: root.workspace,
          env: fixtureEnv(root, activeGateway),
          timeoutMs: 30_000,
        },
      );
      if (result.code !== 0) {
        // The failed run's folder stays for its diagnostics; the test's other folders still go.
        const kept = cleanupRoots.indexOf(root.root);
        if (kept >= 0) cleanupRoots.splice(kept, 1);
        writeFileSync(join(root.root, "scoped-refresh-stdout.log"), result.stdout);
        writeFileSync(join(root.root, "scoped-refresh-stderr.log"), result.stderr);
        writeFileSync(
          join(root.root, "scoped-refresh-diagnostics.json"),
          JSON.stringify({
            childMode,
            result,
            allowedWire: existsSync(allowedWirePath) ? readWire(allowedWirePath) : [],
            deniedWire: existsSync(deniedWirePath) ? readWire(deniedWirePath) : [],
            gatewayRequests: activeGateway.requests.map((request) => request.body),
          }, null, 2),
        );
        throw new Error(`scoped refresh failed; retained artifacts: ${root.root}`);
      }
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain("SCOPED_REFRESH_PARENT_READY");
      expect(JSON.parse(result.stdout).output).toContain("SCOPED_REFRESH_REPORT_SEEN");

      expect(searchResult).toContain("mcp_allowed_echo");
      expect(searchResult).not.toContain("mcp_denied_blocked");
      const allowedWire = existsSync(allowedWirePath) ? readWire(allowedWirePath) : [];
      const deniedWire = existsSync(deniedWirePath) ? readWire(deniedWirePath) : [];
      expect(deniedWire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(0);
      await expectFixtureProcessesExited([...allowedWire, ...deniedWire]);
    }, 40_000);
  }

  test("live stdio subscription coalesces duplicate changes and refreshes without reconnect", async () => {
    const root = createRoot("subscription-cache", MODERN_FIXTURE, {
      mode: "subscription_cache",
      recoveredToolName: "fresh",
    });
    const freshTool = "mcp_fixture_fresh";
    gateway = startFakeGateway([
      fakeGatewayToolCall("search_initial", "toolbox", { search: "echo" }),
      async () => {
        await Bun.sleep(200);
        return fakeGatewayToolCall("search_fresh", "toolbox", { search: "fresh" });
      },
      fakeGatewayToolCall("select_fresh", "toolbox", { open: freshTool }),
      fakeGatewayToolCall("call_fresh", "toolbox", { run: freshTool, arguments: { text: "stdio" } }),
      fakeGatewayFinalText("Live stdio cache refresh complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the live stdio MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Live stdio cache refresh complete.",
    );
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/list"))
      .toHaveLength(2);
    // One listen; closing stdin at the end ends it with the server.
    expect(wire.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(1);
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(calls).toHaveLength(1);
    expect(calls[0]?.message.params?.name).toBe("fresh");
    expect(gateway.requests.some((entry) => entry.body.includes(freshTool)))
      .toBe(true);
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("legacy stdio consumes an unscoped Tools list change without modern subscription methods", async () => {
    const root = createRoot("legacy-list-changed", LEGACY_FIXTURE, {
      mode: "list_changed",
    });
    const freshTool = "mcp_fixture_fresh";
    gateway = startFakeGateway([
      fakeGatewayToolCall("search_initial", "toolbox", { search: "echo" }),
      async () => {
        writeFileSync(root.invalidationReleasePath, "ready");
        await Bun.sleep(100);
        return fakeGatewayToolCall("search_fresh", "toolbox", { search: "fresh" });
      },
      fakeGatewayToolCall("select_fresh", "toolbox", { open: freshTool }),
      fakeGatewayToolCall("call_fresh", "toolbox", { run: freshTool, arguments: { text: "legacy-stdio" } }),
      fakeGatewayFinalText("Legacy stdio live refresh complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the changed legacy stdio tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const wire = readWire(root.wireLogPath);
    const legacyConnection = wire.filter((entry) =>
      entry.message.method !== "server/discover"
    );
    expect(new Set(legacyConnection.map((entry) => entry.pid)).size).toBe(1);
    expect(wire.filter((entry) => entry.message.method === "server/discover"))
      .toHaveLength(1);
    expect(wire.filter((entry) => entry.message.method === "initialize"))
      .toHaveLength(1);
    expect(wire.filter((entry) => entry.message.method === "tools/list"))
      .toHaveLength(2);
    expect(wire.filter((entry) =>
      entry.message.method === "subscriptions/listen"
    )).toHaveLength(0);
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(calls).toHaveLength(1);
    expect(calls[0]?.message.params?.name).toBe("fresh");
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  // A server that never answers server/discover gets initialize once the
  // 10 s discovery probe ends.
  test("silent legacy discovery preserves time for initialization", async () => {
    const root = createRoot("silent-discovery", LEGACY_FIXTURE);
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_IGNORE_DISCOVERY = "1";
    writeFileSync(profilePath, JSON.stringify(profile));
    gateway = startToolGateway("Silent discovery fallback worked.");
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Use the legacy tool"], {
      cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000,
    });
    expect(result.code, result.stderr || result.stdout).toBe(0);
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
    expect(wire.filter((entry) => entry.message.method === "server/discover")).toHaveLength(1);
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("method-not-found discovery negotiates the latest supported legacy stdio version", async () => {
    const root = createRoot("legacy-method-not-found-latest", LEGACY_FIXTURE, {
      legacyVersion: "2025-11-25",
      legacyDiscoveryMethodNotFound: true,
    });
    gateway = startToolGateway("Latest legacy stdio negotiation complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the legacy stdio MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Latest legacy stdio negotiation complete.",
    );
    const wire = readWire(root.wireLogPath);
    const discover = wire.filter((entry) => entry.message.method === "server/discover");
    const initialize = wire.filter((entry) => entry.message.method === "initialize");
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(discover).toHaveLength(1);
    expect(initialize).toHaveLength(1);
    expect(initialize[0]?.message.params?.protocolVersion).toBe("2025-11-25");
    // initialize runs in the process that answered discovery.
    expect(initialize[0]?.pid).toBe(discover[0]?.pid);
    expect(calls).toHaveLength(1);
    expect(calls[0]?.pid).toBe(initialize[0]?.pid);
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("invalid-params discovery falls back through initialize and tools call", async () => {
    const root = createRoot("legacy-invalid-params", LEGACY_FIXTURE, {
      legacyVersion: "2025-11-25",
      legacyDiscoveryInvalidParams: true,
    });
    gateway = startToolGateway("Invalid params fallback complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the legacy stdio MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(
      "Invalid params fallback complete.",
    );
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "server/discover"))
      .toHaveLength(1);
    expect(wire.filter((entry) => entry.message.method === "initialize"))
      .toHaveLength(1);
    expect(wire.filter((entry) => entry.message.method === "tools/list"))
      .toHaveLength(1);
    expect(wire.filter((entry) => entry.message.method === "tools/call"))
      .toHaveLength(1);
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  for (const supportsImages of [true, false]) {
    test(`MCP image results ${supportsImages ? "reach the model as images" : "remain explicit for a text-only model"}`, async () => {
      const root = createRoot("image-output", MODERN_FIXTURE, { mode: "image_result" });
      gateway = startFakeGateway([
        fakeGatewayToolCall("image_select", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("image_call", "toolbox", { run: TOOL_NAME, arguments: { text: "screenshot" } }),
        fakeGatewayFinalText("Image result observed."),
      ], { models: [{ id: MODEL, type: "language", tags: supportsImages ? ["tool-use", "vision", "file-input"] : ["tool-use"] }] });
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Get an image from the fixture"], {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      });
      expect(result.code).toBe(0);
      const request = JSON.parse(gateway.requests.at(-1)!.body);
      const part = request.prompt.flatMap((message: { content?: unknown[] }) => message.content ?? [])
        .find((value: { type?: string; toolCallId?: string }) => value.type === "tool-result" && value.toolCallId === "image_call");
      expect(part).toBeDefined();
      if (supportsImages) {
        expect(part.output.type).toBe("content");
        expect(part.output.value.every((value: { type: string }) => value.type === "text")).toBe(true);
        expect(part.output.value.find((value: { type: string }) => value.type === "text").text).not.toContain("iVBORw0KGgo");
        const imageMessage = request.prompt.find((message: { role?: string; content?: unknown[] }) =>
          message.role === "user" && Array.isArray(message.content) &&
          (message.content as Array<{ type?: string }>).some((entry) => entry.type === "file"));
        expect(imageMessage).toBeDefined();
        const filePart = (imageMessage.content as Array<Record<string, unknown>>).find((entry) => entry.type === "file")!;
        expect(filePart.mediaType).toBe("image/png");
        expect((filePart.data as Record<string, unknown>).type).toBe("data");
        expect(typeof (filePart.data as Record<string, unknown>).data).toBe("string");
      } else {
        expect(part.output.type).toBe("text");
        expect(part.output.value).toContain("not sent: this model receives image input through the vision tool");
        expect(part.output.value).not.toContain("iVBORw0KGgo");
      }
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    }, 30_000);
  }

  /** The Kitty graphics query fx sends a terminal that names itself kitty or Ghostty, and the answer that says it
   * draws images. */
  const IMAGE_QUERY = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
  const IMAGE_QUERY_OK = "\x1b_Gi=31;OK\x1b\\";
  const IMAGE_TRANSMIT = /\x1b_Ga=T,U=1,q=2,f=100,t=f,i=(\d+),c=(\d+),r=(\d+);([A-Za-z0-9+/=]+)\x1b\\/g;

  type ImageTerminal = { term: string; program: string; answers: boolean };
  const GHOSTTY: ImageTerminal = { term: "xterm-ghostty", program: "ghostty", answers: true };

  /** Starts fx on a PTY that acts as `terminal`, with `experimental.inline_tool_images` as `experiment` says, and
   * runs one turn whose MCP call returns `png`. The fake terminal answers fx's image query only when
   * `terminal.answers`. */
  async function runImageTurn(opts: { label: string; experiment: boolean; terminal: ImageTerminal; png: Buffer; tempDir?: string }) {
    const root = createRoot(opts.label, MODERN_FIXTURE, { mode: "image_result", image: opts.png });
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify(opts.experiment ? { experimental: { inline_tool_images: true } } : {}),
    );
    const turnGateway = startFakeGateway([
      fakeGatewayToolCall("image_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("image_call", "toolbox", { run: TOOL_NAME, arguments: { text: "screenshot" } }),
      fakeGatewayFinalText("Image result observed."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] }] });
    const ptyDir = join(root.root, "pty");
    const tempDir = opts.tempDir ?? join(root.root, "tmp");
    mkdirSync(ptyDir, { recursive: true });
    mkdirSync(tempDir, { recursive: true });
    const env = Object.fromEntries(
      Object.entries({
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        // No tmux here: a multiplexer takes the image for itself, so fx draws none inside one.
        TERM: opts.terminal.term,
        TERM_PROGRAM: opts.terminal.program,
        TMPDIR: tempDir,
        FX_SOUND: "0",
        ...fixtureEnv(root, turnGateway),
      }).filter((entry): entry is [string, string] => entry[1] !== undefined),
    );
    const pty = await PtySession.launch({ bin: FX_BIN, cwd: root.workspace, dir: ptyDir, cols: 120, rows: 40, env });
    try {
      expect(await pty.waitForOutput((out) => out.includes("\x1b]7501;state=idle:app=fx\x1b\\"), 20_000)).toBe(true);
      // A terminal that draws images answers the query, as kitty and Ghostty do.
      if (opts.terminal.answers && pty.output().includes(IMAGE_QUERY)) pty.write(IMAGE_QUERY_OK);
      pty.write("Get an image from the fixture\r");
      expect(await pty.waitForOutput((out) => out.includes("\x1b]7501;state=done:app=fx\x1b\\"), 30_000)).toBe(true);
      // The turn's last frame follows its done report.
      expect(await pty.waitForQuietOutput(500, 10_000)).toBe(true);
    } catch (error) {
      await pty.dispose();
      throw error;
    }
    const imageFolders = () => readdirSync(tempDir).filter((name) => name.startsWith("fx-images-"));
    return { root, pty, tempDir, imageFolders };
  }

  const inlineImageCases = [
    { name: "shows an MCP image under its call once experimental.inline_tool_images is on", experiment: true, terminal: GHOSTTY, drawn: true },
    { name: "shows no MCP image while experimental.inline_tool_images is off", experiment: false, terminal: GHOSTTY, drawn: false },
    { name: "shows no MCP image, with the experiment on, when it is not one that draws them", experiment: true, terminal: { term: "xterm-256color", program: "Apple_Terminal", answers: false }, drawn: false },
    // Alacritty started from a Ghostty shell keeps TERM_PROGRAM=ghostty, and never answers the query.
    { name: "shows no MCP image when it names Ghostty but does not answer the image query", experiment: true, terminal: { term: "alacritty", program: "ghostty", answers: false }, drawn: false },
  ];
  for (const imageCase of inlineImageCases) {
    test.skipIf(process.platform === "win32")(
      `${imageCase.experiment ? "[dev-experiment:inline_tool_images] " : ""}a terminal ${imageCase.name}`,
      async () => {
        const png = solidPng(300, 200);
        const { root, pty, tempDir, imageFolders } = await runImageTurn({ label: "inline-image", experiment: imageCase.experiment, terminal: imageCase.terminal, png });
        try {
          const out = pty.output();
          const transmits = [...out.matchAll(IMAGE_TRANSMIT)];
          // fx asks only a terminal that names itself kitty or Ghostty, and only with the experiment on.
          const asks = imageCase.experiment && imageCase.terminal.program === "ghostty";
          expect(out.includes(IMAGE_QUERY)).toBe(asks);
          if (!imageCase.drawn) {
            expect(transmits).toEqual([]);
            expect(out).not.toContain("\u{10EEEE}");
            expect(imageFolders()).toEqual([]);
          } else {
            // The terminal gets the image once, by the name of a private file that holds the tool's own bytes.
            expect(transmits).toHaveLength(1);
            const [, id, cols, rows, encodedPath] = transmits[0]!;
            expect([cols, rows]).toEqual(["30", "10"]);
            const imagePath = Buffer.from(encodedPath!, "base64").toString("utf8");
            expect(dirname(imagePath)).toBe(join(realpathSync(tempDir), imageFolders()[0]!));
            expect(readFileSync(imagePath).equals(png)).toBe(true);
            expect(statSync(imagePath).mode & 0o777).toBe(0o600);
            expect(statSync(dirname(imagePath)).mode & 0o777).toBe(0o700);

            // The transcript shows it as rows of placeholder cells in the image's color, after the escape: ten
            // rows of thirty cells, each row with its own mark, so the terminal draws each row of the image once.
            const imageId = Number(id);
            const color = `\x1b[38;2;${imageId >> 16};${(imageId >> 8) & 0xff};${imageId & 0xff}m`;
            const painted = out.slice(out.indexOf(transmits[0]![0]));
            const rowMarks = ["\u0305", "\u030D", "\u030E", "\u0310", "\u0312", "\u033D", "\u033E", "\u033F", "\u0346", "\u034A"];
            // Each row is exactly thirty cells: no placeholder cell follows its thirtieth, whatever bytes do.
            for (const mark of rowMarks) {
              const row = `\u{10EEEE}${mark}`.repeat(30);
              expect(painted).toContain(`${color}${row}`);
              expect(painted).not.toContain(`${row}\u{10EEEE}`);
            }
            expect(painted).not.toContain("\u{10EEEE}\u034B");
            // The terminal's answer never reaches the composer.
            expect(painted).not.toContain("Gi=31");

            // Ctrl+O draws on the alternate screen, which has none of the main screen's images: the terminal
            // gets the image again, then the same cells.
            const beforeFull = out.length;
            pty.write("\x0f");
            expect(await pty.waitForOutput((now) => now.includes("pgup/pgdn scroll"), 10_000)).toBe(true);
            expect(await pty.waitForQuietOutput(500, 10_000)).toBe(true);
            const full = pty.output().slice(beforeFull);
            expect(full.split(transmits[0]![0]).length - 1).toBe(1);
            expect(full.indexOf(`${color}${`\u{10EEEE}\u0305`.repeat(30)}`)).toBeGreaterThan(full.indexOf(transmits[0]![0]));
            pty.write("\x1b");
            expect(await pty.waitForOutput((now) => now.slice(beforeFull).includes("\x1b[?1049l"), 10_000)).toBe(true);
            expect(await pty.waitForQuietOutput(500, 10_000)).toBe(true);
          }

          pty.write("/quit\r");
          expect(await pty.waitForExit(20_000)).toEqual({ code: 0, signal: null });
          expect(pty.stderr()).toBe("");
          // The exit removes the folder it made.
          expect(imageFolders()).toEqual([]);
        } finally {
          await pty.dispose();
        }
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
      },
      90_000,
    );
  }

  // A close by the window or by a signal removes the images too, not only /quit.
  const imageCloseCases = [
    { name: "the terminal hangs up", close: (pty: PtySession) => pty.hangUp() },
    // kitty and Ghostty send SIGHUP when their window closes.
    { name: "fx gets SIGHUP", close: (pty: PtySession) => process.kill(pty.pid, "SIGHUP") },
    { name: "fx gets SIGTERM", close: (pty: PtySession) => process.kill(pty.pid, "SIGTERM") },
  ];
  for (const closeCase of imageCloseCases) {
    test.skipIf(process.platform === "win32")(
      `[dev-experiment:inline_tool_images] tool images leave no file behind when ${closeCase.name}`,
      async () => {
        const { pty, imageFolders } = await runImageTurn({ label: "inline-image-close", experiment: true, terminal: GHOSTTY, png: solidPng(300, 200) });
        try {
          expect(imageFolders()).toHaveLength(1);
          closeCase.close(pty);
          expect(await pty.waitForExit(20_000)).not.toBeNull();
          expect(imageFolders()).toEqual([]);
        } finally {
          await pty.dispose();
        }
      },
      90_000,
    );
  }

  test.skipIf(process.platform === "win32")(
    "[dev-experiment:inline_tool_images] tool images that a killed fx left behind go when the next fx makes its own folder, and a running fx's stay",
    async () => {
      const shared = realpathSync(mkdtempSync(join("/tmp", "fx-images-shared-")));
      cleanupRoots.push(shared);
      const killed = await runImageTurn({ label: "inline-image-killed", experiment: true, terminal: GHOSTTY, png: solidPng(300, 200), tempDir: shared });
      const killedFolders = killed.imageFolders();
      expect(killedFolders).toHaveLength(1);
      process.kill(killed.pty.pid, "SIGKILL");
      expect(await killed.pty.waitForExit(20_000)).toEqual({ code: null, signal: "SIGKILL" });
      // SIGKILL runs nothing: the folder stays.
      expect(killed.imageFolders()).toEqual(killedFolders);
      await killed.pty.dispose();

      const running = await runImageTurn({ label: "inline-image-running", experiment: true, terminal: GHOSTTY, png: solidPng(200, 100), tempDir: shared });
      const next = await runImageTurn({ label: "inline-image-next", experiment: true, terminal: GHOSTTY, png: solidPng(100, 100), tempDir: shared });
      try {
        const left = next.imageFolders();
        expect(left).toHaveLength(2);
        expect(left).not.toContain(killedFolders[0]!);
        next.pty.write("/quit\r");
        running.pty.write("/quit\r");
        expect(await next.pty.waitForExit(20_000)).toEqual({ code: 0, signal: null });
        expect(await running.pty.waitForExit(20_000)).toEqual({ code: 0, signal: null });
        expect(next.imageFolders()).toEqual([]);
      } finally {
        await next.pty.dispose();
        await running.pty.dispose();
      }
    },
    120_000,
  );

  test("MCP images within request limits reach the model unchanged without a downscale notice", async () => {
    const original = solidPng(3420, 2224);
    const root = createRoot("wide-image-output", MODERN_FIXTURE, { mode: "image_result", image: original });
    gateway = startFakeGateway([
      fakeGatewayToolCall("image_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("image_call", "toolbox", { run: TOOL_NAME, arguments: { text: "screenshot" } }),
      fakeGatewayFinalText("Wide image result observed."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] }] });
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Get an image from the fixture"], {
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      timeoutMs: 20_000,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Wide image result observed.");
    const request = JSON.parse(gateway.requests.at(-1)!.body);
    const part = request.prompt.flatMap((message: { content?: unknown[] }) => message.content ?? [])
      .find((value: { type?: string; toolCallId?: string }) => value.type === "tool-result" && value.toolCallId === "image_call");
    expect(part).toBeDefined();
    expect(part.output.type).toBe("content");
    expect(part.output.value.filter((value: { type: string }) => value.type === "text")
      .map((value: { text: string }) => value.text).join("\n")).not.toContain("[Image downscaled");
    const files = request.prompt
      .filter((message: { role?: string; content?: unknown }) => message.role === "user" && Array.isArray(message.content))
      .flatMap((message: { content: Array<Record<string, unknown>> }) => message.content)
      .filter((entry: Record<string, unknown>) => entry.type === "file");
    expect(files).toHaveLength(1);
    expect(files[0].mediaType).toBe("image/png");
    const sent = Buffer.from((files[0].data as { data: string }).data, "base64");
    expect(sent.equals(original)).toBe(true);
    expect(pngPixelSize(sent)).toEqual({ width: 3420, height: 2224 });
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 30_000);

  test("saved MCP images survive resume without repeating the tool", async () => {
    const root = createRoot("saved-image", MODERN_FIXTURE, { mode: "image_result" });
    const models = [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"] }];
    gateway = startFakeGateway([
      fakeGatewayToolCall("saved_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("saved_image", "toolbox", { run: TOOL_NAME, arguments: { text: "screenshot" } }),
      fakeGatewayFinalText("Screenshot saved."),
    ], { models });
    const first = await runFx(["ask", "--json", "--auto", "Get a screenshot"], {
      cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000,
    });
    expect(first.code).toBe(0);
    const sessionId = JSON.parse(first.stdout).session_id;
    const imageHandle = gateway.requests.at(-1)!.body.match(/image-result-[\w-]+\.txt/)?.[0];
    expect(imageHandle).toBeDefined();
    gateway.stop();
    gateway = startFakeGateway([
      fakeGatewayToolCall("load_saved_image", "read_tool_result", { request: { handle: imageHandle } }),
      fakeGatewayFinalText("The saved screenshot is visible."),
    ], { models });
    const resumed = await runFx(["ask", "--json", "--auto", "--resume", sessionId, "Describe the earlier screenshot"], {
      cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000,
    });
    expect(resumed.code).toBe(0);
    const request = JSON.parse(gateway.requests[0]!.body);
    const result = request.prompt.flatMap((message: { content?: unknown[] }) => message.content ?? [])
      .find((part: { type?: string; toolCallId?: string }) => part.type === "tool-result" && part.toolCallId === "saved_image");
    expect(result.output.type).toBe("content");
    const savedImageMessage = request.prompt.find((message: { role?: string; content?: unknown[] }) =>
      message.role === "user" && Array.isArray(message.content) &&
      (message.content as Array<{ type?: string }>).some((entry) => entry.type === "file"));
    expect(savedImageMessage).toBeDefined();
    const secondRequest = JSON.parse(gateway.requests[1]!.body);
    const loaded = secondRequest.prompt
      .flatMap((message: { content?: unknown[] }) => message.content ?? [])
      .find((part: { type?: string; toolCallId?: string }) => part.type === "tool-result" && part.toolCallId === "load_saved_image");
    expect(loaded.output.type).toBe("content");
    const loadedImageMessage = secondRequest.prompt.find((message: { role?: string; content?: unknown[] }) =>
      message.role === "user" && Array.isArray(message.content) &&
      (message.content as Array<{ type?: string }>).some((entry) => entry.type === "file"));
    expect(loadedImageMessage).toBeDefined();
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
    await expectFixtureProcessesExited(wire);
  }, 40_000);

  test("changed MCP arguments reach the server after earlier failures", async () => {
    const root = createRoot("bounded-equivalent-retries", MODERN_FIXTURE, {
      mode: "tool_failure",
    });
    gateway = startFakeGateway([
      fakeGatewayToolCall("retry_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("retry_call_1", "toolbox", { run: TOOL_NAME, arguments: { text: "one" } }),
      fakeGatewayToolCall("retry_call_2", "toolbox", { run: TOOL_NAME, arguments: { text: "two" } }),
      fakeGatewayToolCall("retry_call_3", "toolbox", { run: TOOL_NAME, arguments: { text: "three" } }),
      fakeGatewayFinalText("Bounded MCP retries complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the failing MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Bounded MCP retries complete.");
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/call"))
      .toHaveLength(3);
    expect(gateway.requests.at(-1)?.body).not.toContain(
      "Repeated MCP tool call blocked: two equivalent attempts failed",
    );
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  for (const retriedLimit of [40, "forty"]) {
    test(`a 2026 server that refuses a call's arguments with -32602 still answers the next call (${JSON.stringify(retriedLimit)})`, async () => {
      const root = createRoot("typed-arguments-refused", MODERN_FIXTURE, { mode: "typed_arguments" });
      gateway = startFakeGateway([
        fakeGatewayToolCall("typed_select", "toolbox", { open: TOOL_NAME }),
        // Text that is not a number stays text, so the server refuses it.
        fakeGatewayToolCall("refused_call", "toolbox", { run: TOOL_NAME, arguments: { limit: "forty" } }),
        fakeGatewayToolCall("retried_call", "toolbox", { run: TOOL_NAME, arguments: { limit: retriedLimit } }),
        fakeGatewayFinalText("Refused MCP arguments complete."),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });

      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Query the typed MCP tool."],
        { cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000 },
      );

      const wire = readWire(root.wireLogPath);
      expect(result.code).toBe(0);
      expect(toolResultText(gateway.requests[2]!.body, "refused_call")).toContain("-32602");
      const retried = toolResultText(gateway.requests[3]!.body, "retried_call");
      expect(retried).toContain(retriedLimit === 40 ? "TYPED_ARGUMENTS_OK" : "-32602");
      expect(retried).not.toContain("unavailable");
      // The refusal is about the arguments, so fx keeps the 2026 session.
      expect(wire.filter((entry) => entry.message.method === "initialize")).toHaveLength(0);
      expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(2);
      expect(new Set(wire.map((entry) => entry.pid)).size).toBe(1);
      await expectFixtureProcessesExited(wire);
    }, 30_000);
  }

  test("typed MCP arguments the model wrote as text reach the server as their schema's types", async () => {
    const root = createRoot("typed-arguments-repaired", MODERN_FIXTURE, { mode: "typed_arguments" });
    gateway = startFakeGateway([
      fakeGatewayToolCall("typed_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("typed_call", "toolbox", {
        run: TOOL_NAME,
        arguments: {
          text: "40",
          limit: "40",
          count: "7",
          verbose: "true",
          queries: "[\"sum:requests{*}\"]",
          filter: "{\"env\":\"prod\"}",
          either: "40",
        },
      }),
      fakeGatewayFinalText("Typed MCP arguments complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Query the typed MCP tool."],
      { cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000 },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Typed MCP arguments complete.");
    const wire = readWire(root.wireLogPath);
    // Only the string fields keep the model's text.
    expect(wire.filter((entry) => entry.message.method === "tools/call").map((entry) => entry.message.params?.arguments))
      .toEqual([{
        text: "40",
        limit: 40,
        count: 7,
        verbose: true,
        queries: ["sum:requests{*}"],
        filter: { env: "prod" },
        either: "40",
      }]);
    const typedResult = toolResultText(gateway.requests[2]!.body, "typed_call");
    expect(typedResult).toContain("TYPED_ARGUMENTS_OK");
    expect(typedResult).not.toContain("-32602");
    // One trace line per changed field, with no argument values in it.
    const trace = readFileSync(root.traceLogPath, "utf8");
    const repaired = trace.split("\n").filter((line) => line.includes("MCP argument sent as its schema's type"));
    expect(repaired.map((line) => line.match(/field=(\S+) type=(\S+)/)?.slice(1))).toEqual([
      ["limit", "number"],
      ["count", "integer"],
      ["verbose", "boolean"],
      ["queries", "array"],
      ["filter", "object"],
    ]);
    for (const line of repaired) {
      expect(line).toContain("server=fixture tool=echo");
      expect(line).not.toContain("requests");
      expect(line).not.toContain("prod");
    }
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("MCP arguments that aren't their schema's type reach the server as the model wrote them", async () => {
    const root = createRoot("typed-arguments-kept", MODERN_FIXTURE, { mode: "typed_arguments" });
    const sent = {
      text: "true",
      limit: "forty",
      count: "4.5",
      verbose: "True",
      queries: "[\"unclosed\"",
      filter: "[1]",
      either: "40",
    };
    gateway = startFakeGateway([
      fakeGatewayToolCall("kept_select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("kept_call", "toolbox", { run: TOOL_NAME, arguments: sent }),
      fakeGatewayFinalText("Kept MCP arguments complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Query the typed MCP tool."],
      { cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000 },
    );

    expect(result.code).toBe(0);
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/call").map((entry) => entry.message.params?.arguments))
      .toEqual([sent]);
    // The server's own error reaches the model.
    const keptResult = toolResultText(gateway.requests[2]!.body, "kept_call");
    expect(keptResult).toContain("-32602");
    expect(keptResult).toContain("validating /properties/limit");
    expect(readFileSync(root.traceLogPath, "utf8")).not.toContain("MCP argument sent as its schema's type");
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("successful discovery selects the latest legacy version from an oldest-first list", async () => {
    const root = createRoot("legacy-discovery-oldest-first", LEGACY_FIXTURE, {
      legacyVersion: "2025-11-25",
      legacyDiscoveryVersions: ["2024-11-05", "2025-06-18", "2025-11-25"],
    });
    gateway = startToolGateway("Ordered legacy stdio negotiation complete.");

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Use the legacy stdio MCP tool."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const wire = readWire(root.wireLogPath);
    const discover = wire.filter((entry) => entry.message.method === "server/discover");
    const initialize = wire.filter((entry) => entry.message.method === "initialize");
    expect(discover).toHaveLength(1);
    expect(initialize).toHaveLength(1);
    expect(initialize[0]?.message.params?.protocolVersion).toBe("2025-11-25");
    // initialize runs in the process that answered discovery.
    expect(initialize[0]?.pid).toBe(discover[0]?.pid);
    expect(wire.filter((entry) => entry.message.method === "tools/call"))
      .toHaveLength(1);
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  // A server that dies while starting is reported in its own words.
  test("fx mcp show reports how a stdio server that exits during startup ended", async () => {
    const root = createRoot("startup-exit", LEGACY_FIXTURE, {
      mode: "startup_exit",
      recordLaunchAttempts: true,
    });

    const result = await runFx(["mcp", "show", "fixture", "--json"], {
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
    });

    expect(result.code).toBe(1);
    const status = JSON.parse(result.stdout);
    expect(status.status).toBe("retrying");
    expect(status.error).toContain("exited with code 7");
    expect(status.error).toContain("npm error code E401");
    const launches = readAttemptedPids(root.launchLogPath);
    expect(launches).toHaveLength(1);
    await expectProcessesExited(launches);
  }, 30_000);

  // A start gets 30 s from launch, so a 2025 server that never answers
  // initialize fails then instead of after the 60 s request timeout. What it
  // wrote instead of an answer is quoted.
  test("fx mcp show ends the start of a 2025 stdio server that answers with a line that isn't JSON, and quotes it", async () => {
    const root = createRoot("startup-garbage", LEGACY_FIXTURE, {
      mode: "startup_garbage",
      recordLaunchAttempts: true,
    });

    const started = Date.now();
    const result = await runFx(["mcp", "show", "fixture", "--json"], {
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_TRACE_LOG: root.traceLogPath,
        FX_TRACE_SCOPES: "mcp",
      },
      timeoutMs: 45_000,
    });

    expect(result.code).toBe(1);
    const elapsed = Date.now() - started;
    expect(elapsed).toBeGreaterThan(29_000);
    expect(elapsed).toBeLessThan(40_000);
    const status = JSON.parse(result.stdout);
    expect(status.error).toContain("not json");
    const launches = readAttemptedPids(root.launchLogPath);
    expect(launches).toHaveLength(1);
    await expectProcessesExited(launches);
  }, 60_000);

  // A banner on stdout is a common server mistake; it's quoted.
  test("fx mcp show quotes the stdout line a 2026 stdio server wrote instead of answering", async () => {
    const root = createRoot("modern-startup-garbage", MODERN_FIXTURE, {
      mode: "startup_garbage",
      recordLaunchAttempts: true,
    });

    const result = await runFx(["mcp", "show", "fixture", "--json"], {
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
    });

    expect(result.code).toBe(1);
    const status = JSON.parse(result.stdout);
    expect(status.error).toContain("Server started on stdio");
    const launches = readAttemptedPids(root.launchLogPath);
    expect(launches.length).toBeGreaterThanOrEqual(1);
    await expectProcessesExited(launches);
  }, 30_000);

  test("fx ask search tells the model why a named stdio server failed to start", async () => {
    const root = createRoot("ask-startup-exit", LEGACY_FIXTURE, {
      mode: "startup_exit",
      recordLaunchAttempts: true,
    });
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("search_failed", "toolbox", { search: "fixture tools", server: "fixture" }),
      fakeGatewayFinalText("STARTUP_FAILURE_REPORTED"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Find the fixture tools."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("STARTUP_FAILURE_REPORTED");
    const searchResult = toolResultText(activeGateway.requests[1]?.body ?? "", "search_failed");
    expect(searchResult).toContain("MCP server 'fixture' is unavailable: ");
    // The server's own words: its exit code and last stderr lines.
    expect(searchResult).toContain("exited with code 7");
    expect(searchResult).toContain("npm error code E401");
    await expectProcessesExited(readAttemptedPids(root.launchLogPath));
  }, 30_000);

  test("fx ask tells the model why a stopped stdio server could not restart", async () => {
    const root = createRoot("ask-restart-failed", MODERN_FIXTURE, {
      mode: "exit_after_result",
      recordLaunchAttempts: true,
    });
    // The first launch runs the server; every relaunch fails during startup.
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.command = [
      "/bin/sh",
      "-c",
      `printf '%s\\n' "$$" >> "$FX_MCP_LAUNCH_LOG"
if [ "$(wc -l < "$FX_MCP_LAUNCH_LOG")" -gt 1 ]; then echo 'relaunch blocked by test' >&2; exit 5; fi
exec "$FX_MCP_FIXTURE_RUNTIME" "$FX_MCP_FIXTURE_PATH"`,
    ];
    writeFileSync(profilePath, JSON.stringify(profile));
    let sawFirstExit = true;
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("first_call", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
      async () => {
        // Call again only after the first server has exited.
        const firstExited = () => {
          const [pid] = readAttemptedPids(root.launchLogPath);
          return pid !== undefined && !isProcessAlive(pid);
        };
        const deadline = Date.now() + 5_000;
        while (!firstExited()) {
          if (Date.now() >= deadline) {
            sawFirstExit = false;
            break;
          }
          await Bun.sleep(20);
        }
        return fakeGatewayToolCall("second_call", "toolbox", { run: TOOL_NAME, arguments: { text: "second" } });
      },
      fakeGatewayFinalText("RESTART_FAILURE_REPORTED"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;

    const started = Date.now();
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the fixture tool twice."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    expect(sawFirstExit, "fx never saw the first server exit").toBe(true);
    expect(result.code).toBe(0);
    // The second call fails with the relaunch it waited for, not after
    // every try the backoff allows.
    expect(Date.now() - started).toBeLessThan(15_000);
    expect(JSON.parse(result.stdout).output).toContain("RESTART_FAILURE_REPORTED");
    expect(activeGateway.requests[2]?.body).toContain("MODERN_MCP_TOOL_RESULT:first");
    // The relaunch's own words reach the model: its exit code and stderr.
    const secondResult = toolResultText(activeGateway.requests[3]?.body ?? "", "second_call");
    expect(secondResult).toContain("exited with code 5");
    expect(secondResult).toContain("relaunch blocked by test");
    const launches = readAttemptedPids(root.launchLogPath);
    expect(launches.length).toBeGreaterThanOrEqual(2);
    await expectProcessesExited(launches);
  }, 30_000);

  for (
    const malformed of [
      { mode: "response_missing_jsonrpc", label: "missing jsonrpc" },
      { mode: "response_wrong_jsonrpc", label: "wrong jsonrpc" },
      { mode: "response_missing_payload", label: "missing result and error" },
      { mode: "response_ambiguous_payload", label: "result and error together" },
    ] as const
  ) {
    // A reply with a pending request's id that isn't valid JSON-RPC fails
    // that request at once, here the start's discover, not at its timeout.
    test(`malformed stdio response with ${malformed.label} fails deferred activation and reaps the child`, async () => {
      const root = createRoot(`malformed-${malformed.mode}`, MODERN_FIXTURE, {
        mode: malformed.mode,
      });
      gateway = startFakeGateway([
        fakeGatewayToolCall("search_malformed", "toolbox", { search: "fixture" }),
        fakeGatewayFinalText("Malformed stdio fixture isolated."),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });

      const started = Date.now();
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Exercise the malformed MCP fixture."],
        {
          cwd: root.workspace,
          env: fixtureEnv(root, gateway),
          timeoutMs: 20_000,
        },
      );

      expect(result.code).toBe(0);
      expect(Date.now() - started).toBeLessThan(5_000);
      expect(gateway.requests[0]?.body).not.toContain(TOOL_NAME);
      const wire = readWire(root.wireLogPath);
      expect(wire.some((entry) => entry.message.method === "server/discover"))
        .toBe(true);
      await expectFixtureProcessesExited(wire);
    }, 30_000);
  }

  for (
    const fixture of [
      {
        label: "modern",
        path: MODERN_FIXTURE,
        result: MODERN_RESULT,
        expectedLaunches: 1,
        expectedMethods: ["server/discover", "subscriptions/listen", "tools/list", "tools/call"],
      },
      {
        label: "legacy",
        path: LEGACY_FIXTURE,
        result: LEGACY_RESULT,
        // Discovery and initialize share one process.
        expectedLaunches: 1,
        expectedMethods: [
          "server/discover",
          "initialize",
          "notifications/initialized",
          "tools/list",
          "tools/call",
        ],
      },
    ] as const
  ) {
    test(`fx ask calls the ${fixture.label} stdio fixture`, async () => {
      const root = createRoot(`ask-${fixture.label}`, fixture.path, {
        recordLaunchAttempts: true,
      });
      const activeGateway = startToolGateway(`${fixture.label} MCP complete.`);
      gateway = activeGateway;
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", `Call the ${fixture.label} MCP fixture.`],
        {
          cwd: root.workspace,
          env: fixtureEnv(root, activeGateway),
          timeoutMs: 20_000,
        },
      );

      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toContain(`${fixture.label} MCP complete.`);
      expect(activeGateway.requests).toHaveLength(3);
      expect(activeGateway.requests[2]?.body).toContain(`${fixture.result}:hello`);
      expect(readAttemptedPids(root.launchLogPath)).toHaveLength(
        fixture.expectedLaunches,
      );

      const wire = readWire(root.wireLogPath);
      // A 2026 server's listen goes out beside the first tools/list, in
      // either order.
      const methods = wire.map((entry) => entry.message.method);
      expect([...methods].sort()).toEqual([...fixture.expectedMethods].sort());
      expect(methods[0]).toBe("server/discover");
      expect(methods.at(-1)).toBe("tools/call");
      if (fixture.label === "modern") {
        for (const entry of wire) {
          const meta = entry.message.params?._meta as Record<string, unknown>;
          expect(meta["io.modelcontextprotocol/protocolVersion"]).toBe("2026-07-28");
          // A shared server runs in one owner for every session that wants
          // it, so it hears the union of their question UIs. fx ask shows
          // none itself, and a question it cannot show is declined. A server
          // this session runs itself, as on a home whose owner socket path is
          // too long, hears no capability at all.
          const capabilities = meta["io.modelcontextprotocol/clientCapabilities"] as Record<string, unknown> | undefined;
          expect([[], ["elicitation"]]).toContainEqual(Object.keys(capabilities ?? {}));
        }
      } else {
        expect(new Set(wire.map((entry) => entry.pid)).size).toBe(1);
        // initialize follows server/discover in the same process.
        const initialize = wire.find((entry) => entry.message.method === "initialize");
        expect(initialize?.sequence).toBe(2);
        // Each request carries its own progress token.
        const list = wire.find((entry) => entry.message.method === "tools/list");
        expect(list?.message.params?._meta).toEqual({
          progressToken: expect.any(Number),
        });
        const call = wire.find((entry) => entry.message.method === "tools/call");
        expect(call?.message.params?._meta).toEqual({
          progressToken: expect.any(Number),
        });
      }
      await expectFixtureProcessesExited(wire);
    });
  }

  // As the MCP SDKs do, fx gives a stdio server only HOME, LOGNAME, PATH,
  // SHELL, TERM and USER of its environment, then the server's own `env`;
  // never fx's Gateway key or anything else.
  test("a stdio server gets only the MCP SDKs' few variables of fx's, then its config's env", async () => {
    const root = createRoot("ask-environment-sdk", MODERN_FIXTURE, { captureEnvironment: true });
    const namesPath = join(root.root, "mcp-environment-names.json");
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_ENV_NAMES_CAPTURE = namesPath;
    writeFileSync(profilePath, JSON.stringify(profile));
    const configured = Object.keys(profile.mcp.fixture.environment);
    const activeGateway = startToolGateway("Environment kept small.");
    gateway = activeGateway;
    const parentPath = process.env.PATH ?? "/usr/bin:/bin";

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the environment MCP fixture."],
      {
        cwd: root.workspace,
        env: {
          ...fixtureEnv(root, activeGateway),
          PATH: parentPath,
          FX_MCP_INHERITED_SENTINEL: "inherited-parent-value",
          HTTPS_PROXY: "http://proxy.example.test:8080",
        },
        timeoutMs: 20_000,
      },
    );

    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Environment kept small.");
    expect(JSON.parse(readFileSync(root.environmentCapturePath, "utf8"))).toEqual({
      configured: "configured",
      path: parentPath,
      home: root.home,
    });
    const names = JSON.parse(readFileSync(namesPath, "utf8")) as string[];
    const allowed = new Set(["HOME", "LOGNAME", "PATH", "SHELL", "TERM", "USER", ...configured]);
    expect(names.filter((name) => !allowed.has(name))).toEqual([]);
    expect(names).not.toContain("AI_GATEWAY_API_KEY");
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 30_000);

  for (const discovery of ["select", "search"] as const) {
    test(`targeted MCP ${discovery} leaves unrelated optional servers dormant`, async () => {
      const root = createRoot("targeted-activation", MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      const unrelatedWire = join(root.root, "unrelated-wire.jsonl");
      profile.mcp.unrelated = { ...profile.mcp.fixture, environment: {
        ...profile.mcp.fixture.environment,
        FX_MCP_MODE: "stall_startup", FX_MCP_WIRE_LOG: unrelatedWire,
        FX_MCP_PID_PATH: join(root.root, "unrelated.pid"),
      } };
      writeFileSync(profilePath, JSON.stringify(profile));
      gateway = startFakeGateway([
        discovery === "select"
          ? fakeGatewayToolCall("target_select", "toolbox", { open: TOOL_NAME })
          : fakeGatewayToolCall("target_search", "toolbox", { search: "echo", server: "fixture" }),
        fakeGatewayToolCall("target_call", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
        fakeGatewayFinalText("Targeted server works."),
      ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Use the fixture server"], {
        cwd: root.workspace, env: fixtureEnv(root, gateway), timeoutMs: 20_000,
      });
      expect(result.code, result.stderr || result.stdout).toBe(0);
      expect(existsSync(unrelatedWire)).toBe(false);
      expect(readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    }, 30_000);
  }

  test("fx ask does not start an unused optional MCP server", async () => {
    const root = createRoot("ask-unused-optional", MODERN_FIXTURE, {
      recordLaunchAttempts: true,
    });
    const activeGateway = startFakeGateway([
      fakeGatewayFinalText("No MCP operation needed."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Answer without using MCP."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 10_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("No MCP operation needed.");
    expect(activeGateway.requests).toHaveLength(1);
    expect(readAttemptedPids(root.launchLogPath)).toHaveLength(0);
    expect(existsSync(root.wireLogPath)).toBe(false);
  }, 15_000);

  test("fx ask accepts the official legacy SDK Draft 7 tool schema", async () => {
    const root = createRoot("ask-legacy-draft7", LEGACY_FIXTURE, {
      mode: "draft7_schema",
    });
    const activeGateway = startToolGateway("Legacy Draft 7 complete.");
    gateway = activeGateway;
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the legacy Draft 7 MCP fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Legacy Draft 7 complete.");
    expect(activeGateway.requests[2]?.body).toContain(`${LEGACY_RESULT}:hello`);
    const wire = readWire(root.wireLogPath);
    expect(wire.map((entry) => entry.message.method)).toEqual([
      "server/discover",
      "initialize",
      "notifications/initialized",
      "tools/list",
      "tools/call",
    ]);
    expect(wire.find((entry) => entry.message.method === "tools/call")?.message.params?.arguments)
      .toEqual({ text: "hello" });
    await expectFixtureProcessesExited(wire);
  });

  test("fx ask lets the legacy server validate Draft 7 arguments", async () => {
    const root = createRoot("ask-legacy-draft7-invalid", LEGACY_FIXTURE, {
      mode: "draft7_schema",
      draft7Pattern: "^\\S+$",
    });
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "\u00A0" } }),
      fakeGatewayFinalText("Legacy Draft 7 invalid complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Try invalid legacy Draft 7 arguments."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const resultPart = JSON.parse(activeGateway.requests[2]!.body).prompt
      .flatMap((message: { content?: unknown[] }) => message.content ?? [])
      .find((part: { type?: string; toolCallId?: string }) => part.type === "tool-result" && part.toolCallId === "call_mcp");
    expect(resultPart.output.type).toBe("error-text");
    expect(resultPart.output.value).toContain("text violates the server pattern");
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
    await expectFixtureProcessesExited(wire);
  });

  test("fx ask routes legacy stdio progress", async () => {
    const root = createRoot("ask-legacy-progress", LEGACY_FIXTURE, {
      mode: "progress",
    });
    const activeGateway = startToolGateway("Legacy progress complete.");
    gateway = activeGateway;
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the legacy MCP fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toContain("Legacy MCP fixture halfway");
    const wire = readWire(root.wireLogPath);
    const call = wire.find((entry) => entry.message.method === "tools/call");
    expect(call?.message.params?._meta).toEqual({
      progressToken: expect.any(Number),
    });
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("noninteractive fx ask returns typed input-required without fabricating a continuation", async () => {
    const root = createRoot("ask-mrtr", MODERN_FIXTURE, {
      mode: "mrtr_input_required",
    });
    const activeGateway = startToolGateway("MRTR Ask boundary complete.");
    gateway = activeGateway;
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the MRTR MCP fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    // With no way to ask, the call ends and the model hears why; nothing is
    // made up and sent back to the server.
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("MRTR Ask boundary complete.");
    expect(activeGateway.requests).toHaveLength(3);
    expect(toolResultText(activeGateway.requests[2]?.body ?? "", "call_mcp")).toBe(
      "MCP server 'fixture' ended the call: the server asked for input fx can't give.",
    );
    expect(activeGateway.requests[1]?.body).not.toContain("inputResponses");
    const wire = readWire(root.wireLogPath);
    const calls = wire.filter(
      (entry) => entry.message.method === "tools/call",
    );
    expect(calls).toHaveLength(1);
    expect(calls[0]?.message.params?.inputResponses).toBeUndefined();
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("fx ask tells the model that a stdio call outlived its operation timeout", async () => {
    const root = createRoot("ask-operation-timeout", MODERN_FIXTURE, {
      mode: "stall_operation",
      operationTimeoutMs: 1_500,
    });
    const activeGateway = startToolGateway("Operation timeout complete.", root.wireLogPath);
    gateway = activeGateway;
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the stalled MCP fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    // fx stops waiting, cancels the call on the server, and tells the model
    // why and how to wait longer, rather than that the call was cancelled.
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Operation timeout complete.");
    expect(activeGateway.requests).toHaveLength(3);
    const toolResult = toolResultText(activeGateway.requests[2]?.body ?? "", "call_mcp");
    expect(toolResult).toStartWith("fx stopped waiting for MCP server 'fixture': it did not answer within its operation timeout.");
    expect(toolResult).toContain("Raise operation_timeout_ms for this server in its MCP config if it needs longer.");
    expect(toolResult).not.toContain("Cancelled");
    const wire = readWire(root.wireLogPath);
    const call = wire.filter((entry) => entry.message.method === "tools/call").at(-1);
    const cancelled = wire.find((entry) => entry.message.method === "notifications/cancelled");
    expect(cancelled?.message.params?.requestId).toBe(call?.message.id);
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test("fx ask ends a call that a refused line leaves silent 30 seconds later, as malformed, and cancels it; one that shows progress, or starts after the line, goes on", async () => {
    // Each server writes a line fx refuses and cannot attach to the call (its id comes after the
    // bad part, or it has none, or it has two), then says nothing. Until now fx waited out the operation timeout,
    // 5 minutes by default, and then said that the server did not answer.
    const variants: Array<[string, RefusedCall]> = [
      ["bytes that are not UTF-8, the id after them", { bad: "utf8_last", then: "silent" }],
      ["JSON nested past the engine's limit, the id last", { bad: "deep_last", then: "silent" }],
      ["a line with no JSON in it", { bad: "garbage", then: "silent" }],
      // `responseId` refuses a repeated `id` as the engine's decoder does, so this line names no call.
      ["the id written twice", { bad: "duplicate_id", then: "silent" }],
    ];
    // All of them at once, so the test takes as long as its slowest wait, not their sum.
    const [runs, progress, later] = await Promise.all([
      Promise.all(variants.map(([, spec], index) => askRefused(`refused-grace-${index}`, [spec], 75_000, true))),
      // The line, then 36 s of work with progress for the call's own token: the grace is cleared.
      askRefused("refused-progress", [{ bad: "garbage", slowMs: 36_000, progressEveryMs: 4_000 }]),
      // The first call ends at once; the second starts after the line and is slow with no
      // progress at all: it gets no grace, so it returns its result after 36 s.
      askRefused("refused-later", [{ bad: "garbage" }, { slowMs: 36_000 }]),
    ]);
    for (const [index, run] of runs.entries()) {
      const what = variants[index]![0];
      expect({ what, code: run.code, requests: run.requests }).toEqual({ what, code: 0, requests: 3 });
      expect({ what, text: run.results[0] }).toEqual({
        what,
        text: expect.stringContaining("the server's answer was malformed"),
      });
      expect(run.results[0]).not.toContain("operation timeout");
      // About 30 s after the line: not at once, and nowhere near the 300 s default.
      expect({ what, late: run.seconds > 28, early: run.seconds < 55 }).toEqual({ what, late: true, early: true });
      const call = run.wire.filter((entry) => entry.message.method === "tools/call").at(-1);
      const cancelled = run.wire.find((entry) => entry.message.method === "notifications/cancelled");
      expect({ what, cancelled: cancelled?.message.params?.requestId }).toEqual({ what, cancelled: call?.message.id });
      // The debug trace says what ended the call and how long the line was. Nothing of the line.
      expect({ what, line: run.trace.match(/MCP call ended server=fixture transport=stdio code=malformed reason=unreadable_line bytes=\d+/)?.[0] }).toEqual({
        what,
        line: expect.stringContaining("code=malformed"),
      });
      for (const text of ["xxxxxxxxxxxxxxxxxxxx", '"jsonrpc"', "structuredContent", '{"a":{"a":']) {
        expect({ what, text, traced: run.trace.includes(text) }).toEqual({ what, text, traced: false });
      }
    }
    // A call that showed progress, or started after the line, was not ended: no such line.
    expect(progress.trace).not.toContain("code=malformed");
    expect(later.trace).not.toContain("code=malformed");
    expect({ code: progress.code, requests: progress.requests }).toEqual({ code: 0, requests: 3 });
    expect(progress.results[0]).toContain(LEGACY_RESULT);
    expect(progress.seconds).toBeGreaterThan(33);
    expect({ code: later.code, requests: later.requests }).toEqual({ code: 0, requests: 4 });
    expect(later.results[0]).toContain(LEGACY_RESULT);
    expect(later.results[1]).toContain(LEGACY_RESULT);
    expect(later.results[1]).not.toContain("malformed");
    expect(later.seconds).toBeGreaterThan(33);
  }, 90_000);

  test("fx ask ends a call at once when the line fx refused was read as far as its id, and gives no grace for a line that names a call that is not in flight", async () => {
    // Each server writes the call's id first, then a part fx cannot read, then says nothing. Until now fx dropped the id with the
    // rest of the line and waited out the 30 second grace.
    const variants: Array<[string, RefusedCall]> = [
      ["bytes that are not UTF-8 after the id", { bad: "utf8_first", then: "silent" }],
      ["JSON nested past the engine's limit after the id", { bad: "deep_first", then: "silent" }],
      ["a result written twice after the id, the second time with an escape", { bad: "duplicate_escaped", then: "silent" }],
      ["a reply cut after its id", { bad: "cut", then: "silent" }],
    ];
    const [runs, stray] = await Promise.all([
      Promise.all(variants.map(([, spec], index) => askRefused(`refused-named-${index}`, [spec], 30_000))),
      // The id of a call that is not in flight, then bytes that are not UTF-8: a stray, like a late reply, so it gives the call no
      // grace, and the call returns its own result 36 seconds later.
      askRefused("refused-stray", [{ bad: "other_id", slowMs: 36_000 }]),
    ]);
    for (const [index, run] of runs.entries()) {
      const what = variants[index]![0];
      expect({ what, code: run.code, requests: run.requests }).toEqual({ what, code: 0, requests: 3 });
      expect({ what, text: run.results[0] }).toEqual({ what, text: expect.stringContaining("invalid reply") });
      expect(run.results[0]).not.toContain("operation timeout");
      expect(run.results[0]).not.toContain("the server's answer was malformed");
      // At once: nowhere near the 30 second grace.
      expect({ what, seconds: run.seconds < 15 }).toEqual({ what, seconds: true });
      expect({ what, graced: run.trace.includes("code=malformed") }).toEqual({ what, graced: false });
    }
    expect({ code: stray.code, requests: stray.requests }).toEqual({ code: 0, requests: 3 });
    expect(stray.results[0]).toContain(LEGACY_RESULT);
    expect(stray.trace).not.toContain("code=malformed");
    expect(stray.seconds).toBeGreaterThan(33);
  }, 90_000);

  test("fx ask still returns a valid reply that follows a refused line inside the grace, and ends at once when the server exits", async () => {
    const [late, notified, cut] = await Promise.all([
      askRefused("refused-valid-late", [{ bad: "utf8_last", slowMs: 3_000 }], 30_000),
      askRefused("refused-notification", [{ bad: "garbage" }], 30_000),
      askRefused("refused-cut", [{ bad: "cut_no_id", then: "exit" }], 30_000),
    ]);
    for (const run of [late, notified]) {
      expect({ code: run.code, requests: run.requests }).toEqual({ code: 0, requests: 3 });
      expect(run.results[0]).toContain(LEGACY_RESULT);
      expect(run.seconds).toBeLessThan(20);
    }
    expect({ code: cut.code, requests: cut.requests }).toEqual({ code: 0, requests: 3 });
    expect(cut.results[0]).toContain("the server went away");
    expect(cut.seconds).toBeLessThan(20);
  }, 60_000);

  test.skipIf(!tmuxAvailable())(
    "the TUI calls the modern stdio fixture through the shared runtime",
    async () => {
      const root = createRoot("tui-modern", MODERN_FIXTURE, {
        mode: "progress",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Modern MCP TUI complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the modern MCP fixture.");
      // The server's progress note shows on the working line.
      await tui.waitForText("MCP fixture halfway", 20_000);
      await tui.waitForText("Modern MCP TUI complete.", 20_000);

      const scrollback = await tui.captureFullScrollback();
      expect(scrollback).toContain(`Used ${TOOL_ROW}`);
      expect(activeGateway.requests).toHaveLength(3);
      expect(activeGateway.requests[2]?.body).toContain(`${MODERN_RESULT}:hello`);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const wire = readWire(root.wireLogPath);
      // The listen goes out beside the first tools/list, in either order.
      expect(wire.map((entry) => entry.message.method).sort()).toEqual([
        "server/discover",
        "subscriptions/listen",
        "tools/call",
        "tools/list",
      ]);
      const call = wire.find((entry) => entry.message.method === "tools/call");
      expect(call?.message.params?._meta).toMatchObject({
        progressToken: expect.any(Number),
      });

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI shows a safe MCP failure detail while preserving model context",
    async () => {
      const root = createRoot("tui-tool-failure", MODERN_FIXTURE, {
        mode: "tool_failure",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("MCP failure detail complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 32,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the failing MCP fixture once.");
      // The failed call's reason follows its row on the same line.
      await tui.waitForText(
        " · Invalid input: labels require at least one item retry rejected",
        20_000,
      );
      await tui.waitForText("MCP failure detail complete.", 20_000);

      const scrollback = await tui.captureFullScrollback();
      expect(scrollback).toContain(`└ Couldn't use ${TOOL_ROW} · Invalid input: labels require at least one item retry rejected`);
      expect(scrollback).not.toContain("\\x0a");
      expect(activeGateway.requests.at(-1)?.body).toContain(
        "Invalid input: labels require at least one item",
      );
      expect(activeGateway.requests.at(-1)?.body).toContain("item\\\\nretry rejected");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const wire = readWire(root.wireLogPath);
      expect(wire.filter((entry) => entry.message.method === "tools/call"))
        .toHaveLength(1);

      // A resume shows the failed call's row in the same words.
      const compactRows = (screen: string) =>
        screen.split("\n").map((line) => line.trim()).filter((line) => /^[●├└] /.test(line));
      const live = compactRows(scrollback);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      await expectFixtureProcessesExited(wire);
      const resumedStderrPath = join(root.root, "resumed-stderr.log");
      tui = await TmuxSession.create({
        cmd: `${JSON.stringify(FX_BIN)} --resume last`,
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 32,
        stderrPath: resumedStderrPath,
        env: fixtureEnv(root, activeGateway),
      });
      await tui.waitForComposer(15_000);
      await tui.waitForText("MCP failure detail complete.", 15_000);
      // The row keeps its reason after a resume: core's resumed line reads
      // the cause from the call's saved result, as the live line did, and
      // Ctrl+O shows that line.
      expect(compactRows(await tui.captureFullScrollback())).toEqual(live);
      await tui.sendKeys("C-o");
      await tui.waitForText(`Couldn't use ${TOOL_ROW}: Invalid input: labels require at least one item retry rejected`, 10_000);
      await tui.sendKeys("Escape");
      await tui.waitForComposer(10_000);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    45_000,
  );

  // A call that did not run names its server and tool, as a call that ran
  // does, live and after a resume, and so does the toolbox open before it.
  async function expectUnrunCallRows(
    root: FixtureRoot,
    activeGateway: ReturnType<typeof startFakeGateway>,
    finalText: string,
    row: string,
    options: { env?: Record<string, string>; answer?: (session: TmuxSession) => Promise<void>; alias?: string } = {},
  ) {
    const alias = options.alias ?? TOOL_NAME;
    const compactRows = (screen: string) =>
      screen.split("\n").map((line) => line.trim()).filter((line) => /^[●├└▪] /.test(line));
    const stderrPath = join(root.root, "stderr.log");
    const env = { ...fixtureEnv(root, activeGateway), ...options.env };
    tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath, env });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the MCP fixture.");
    await options.answer?.(tui);
    await tui.waitForReplyAndTurnEnd(finalText, 20_000);
    const live = compactRows(await tui.captureFullScrollback());
    expect(live).toContain(`└ ${row}`);
    expect(live.filter((line) => line.startsWith("├ Loaded "))).toHaveLength(1);
    expect(live.filter((line) => line.includes(alias))).toEqual([]);
    expect(readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call")).toEqual([]);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await tui.sendText("/quit");
    expect(await tui.waitForSessionEnd(10_000)).toBe(true);

    const resumedStderrPath = join(root.root, "resumed-stderr.log");
    tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath: resumedStderrPath, env });
    await tui.waitForComposer(15_000);
    await tui.waitForText(finalText, 15_000);
    expect(compactRows(await tui.captureFullScrollback())).toEqual(live);
    expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    await tui.kill();
    tui = null;
  }

  test.skipIf(!tmuxAvailable())(
    "the TUI names an MCP call the safety review held by its server and tool, as a held command reads",
    async () => {
      const root = createRoot("tui-held-call", MODERN_FIXTURE, { expectedElicitation: "both" });
      const finalText = "HELD_MCP_CALL_COMPLETE";
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
        fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
        fakeGatewayFinalText(finalText),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
        classifierDecision: "caution",
      });
      gateway = activeGateway;
      await expectUnrunCallRows(root, activeGateway, finalText, `Didn't use ${TOOL_ROW} · safety caution`);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI names an MCP call the user denied by its server and tool",
    async () => {
      const root = createRoot("tui-denied-call", MODERN_FIXTURE, { expectedElicitation: "both" });
      const finalText = "DENIED_MCP_CALL_COMPLETE";
      const activeGateway = startToolGateway(finalText);
      gateway = activeGateway;
      await expectUnrunCallRows(root, activeGateway, finalText, `Didn't use ${TOOL_ROW} · denied`, {
        env: { FX_PERMISSION_MODE: "ask" },
        answer: async (session) => {
          await session.waitForText("Allow this MCP tool call?", 15_000);
          await session.sendKeys("3");
        },
      });
    },
    45_000,
  );

  // A server whose name holds a "_" or a space gives an alias that could be
  // another server's tool, as my_srv's echo could be my's srv_echo. The
  // session records the server and tool of each call it makes, so its rows
  // name them in every state, live and after a resume, before the server
  // connects again.
  function renameFixtureServer(root: FixtureRoot, name: string): string {
    const configPath = join(root.home, ".fx", "mcp.json");
    const config = JSON.parse(readFileSync(configPath, "utf8")) as { mcp: Record<string, unknown> };
    config.mcp[name] = config.mcp.fixture;
    delete config.mcp.fixture;
    writeFileSync(configPath, JSON.stringify(config));
    return aliasOf(name, "echo");
  }

  function startAliasGateway(alias: string, finalText: string, classifierDecision?: "caution") {
    return startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: alias }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: alias, arguments: { text: "hello" } }),
      fakeGatewayFinalText(finalText),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      ...(classifierDecision ? { classifierDecision } : {}),
    });
  }

  for (const server of ["my_srv", "Team notes"]) {
    const label = server.replace(/[^A-Za-z0-9]/g, "-").toLowerCase();
    const serverName = server.charAt(0).toUpperCase() + server.slice(1);

    test.skipIf(!tmuxAvailable())(
      `the TUI names ${server} once a call's result names it, live and after a resume`,
      async () => {
        const root = createRoot(`tui-done-${label}`, MODERN_FIXTURE, { expectedElicitation: "both" });
        const alias = renameFixtureServer(root, server);
        const finalText = "DONE_NAMED_SERVER_COMPLETE";
        const activeGateway = startAliasGateway(alias, finalText);
        gateway = activeGateway;
        const compactRows = (screen: string) =>
          screen.split("\n").map((line) => line.trim()).filter((line) => /^[●├└▪] /.test(line));
        const stderrPath = join(root.root, "stderr.log");
        const env = fixtureEnv(root, activeGateway);
        tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath, env });
        await tui.waitForComposer(15_000);
        await tui.sendText("Call the MCP fixture.");
        await tui.waitForReplyAndTurnEnd(finalText, 20_000);
        await tui.waitForStableComposer(10_000);
        const live = compactRows(await tui.captureFullScrollback());
        expect(live).toContain(`└ Used ${serverName} to echo`);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await tui.sendText("/quit");
        expect(await tui.waitForSessionEnd(10_000)).toBe(true);

        const resumedStderrPath = join(root.root, "resumed-stderr.log");
        tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath: resumedStderrPath, env });
        await tui.waitForComposer(15_000);
        await tui.waitForText(finalText, 15_000);
        expect(compactRows(await tui.captureFullScrollback())).toEqual(live);
        expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
        await tui.kill();
        tui = null;
      },
      45_000,
    );

    test.skipIf(!tmuxAvailable())(
      `the TUI names ${server} for a held call, whose alias could be another server's, live and after a resume`,
      async () => {
        const root = createRoot(`tui-held-${label}`, MODERN_FIXTURE, { expectedElicitation: "both" });
        const alias = renameFixtureServer(root, server);
        const finalText = "HELD_NAMED_SERVER_COMPLETE";
        const activeGateway = startAliasGateway(alias, finalText, "caution");
        gateway = activeGateway;
        await expectUnrunCallRows(root, activeGateway, finalText, `Didn't use ${serverName} to echo · safety caution`, { alias });
      },
      45_000,
    );

    test.skipIf(!tmuxAvailable())(
      `the TUI names ${server} for a denied call, whose alias could be another server's, live and after a resume`,
      async () => {
        const root = createRoot(`tui-denied-${label}`, MODERN_FIXTURE, { expectedElicitation: "both" });
        const alias = renameFixtureServer(root, server);
        const finalText = "DENIED_NAMED_SERVER_COMPLETE";
        const activeGateway = startAliasGateway(alias, finalText);
        gateway = activeGateway;
        await expectUnrunCallRows(root, activeGateway, finalText, `Didn't use ${serverName} to echo · denied`, {
          alias,
          env: { FX_PERMISSION_MODE: "ask" },
          answer: async (session) => {
            await session.waitForText("Allow this MCP tool call?", 15_000);
            await session.sendKeys("3");
          },
        });
      },
      45_000,
    );

    test.skipIf(!tmuxAvailable())(
      `the TUI names ${server} for a running, then cancelled, call`,
      async () => {
        const root = createRoot(`tui-cancel-${label}`, MODERN_FIXTURE, {
          mode: "stall_operation",
          operationTimeoutMs: 30_000,
          expectedElicitation: "both",
        });
        const alias = renameFixtureServer(root, server);
        const activeGateway = startAliasGateway(alias, "CANCELLED_NAMED_SERVER_COMPLETE");
        gateway = activeGateway;
        const compactRows = (screen: string) =>
          screen.split("\n").map((line) => line.trim()).filter((line) => /^[●├└▪] /.test(line));
        const stderrPath = join(root.root, "stderr.log");
        const env = fixtureEnv(root, activeGateway);
        tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath, env });
        await tui.waitForComposer(15_000);
        await tui.sendText("Call the stalled MCP fixture.");
        await tui.waitForText(`└ Using ${serverName} to echo`, 20_000);
        // The call reaches the server, so the session keeps it for the resume.
        await tui.waitForPane(() => readWire(root.wireLogPath).some((entry) => entry.message.method === "tools/call"), 15_000);
        await tui.sendInterruptEscapePair(10_000);
        await tui.waitForText(`Cancelled using ${serverName} to echo`, 10_000);
        await tui.waitForStableComposer(10_000);
        const live = compactRows(await tui.captureFullScrollback());
        expect(live).toContain(`└ Cancelled using ${serverName} to echo`);
        expect(live).toContain(`▪ Cancelled using ${serverName} to echo · What can fx do differently?`);
        expect(live.filter((line) => line.includes("an MCP tool"))).toEqual([]);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await tui.sendText("/quit");
        expect(await tui.waitForSessionEnd(10_000)).toBe(true);

        const resumedStderrPath = join(root.root, "resumed-stderr.log");
        tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath: resumedStderrPath, env });
        await tui.waitForComposer(15_000);
        // A resume shows the call's row as live did, with the server and tool
        // the session recorded.
        await tui.waitForText(`▪ Cancelled using ${serverName} to echo · What can fx do differently?`, 15_000);
        expect(compactRows(await tui.captureFullScrollback())).toEqual(live);
        expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
        await tui.kill();
        tui = null;
      },
      45_000,
    );
  }

  // The alias of `tool` on `server`, the only server configured, as fx
  // gives it (src/core/mcp/tool_names.zig): `mcp_<server>_<tool>` when both
  // are only letters, digits, "_", and "-" and it fits in 64 bytes, and
  // otherwise the start of that name, with every other byte written "_",
  // then "_" and 16 hex digits of the SHA-256 of `<server's byte
  // length>:<server><tool>`. A plain name that ends in "_" and 16 hex digits
  // is hashed too.
  function aliasOf(server: string, tool: string): string {
    const safe = /^[A-Za-z0-9_-]+$/;
    const plain = `mcp_${server}_${tool}`;
    if (safe.test(server) && safe.test(tool) && plain.length <= 64 && !/_[0-9a-f]{16}$/.test(plain)) return plain;
    const spell = (text: string) => Array.from(new TextEncoder().encode(text)).map((byte) => (byte < 128 && /[A-Za-z0-9_-]/.test(String.fromCharCode(byte)) ? String.fromCharCode(byte) : "_")).join("");
    const identity = Buffer.concat([Buffer.from(`${Buffer.byteLength(server)}:`), Buffer.from(server), Buffer.from(tool)]);
    return `${`mcp_${spell(server)}_${spell(tool)}`.slice(0, 47)}_${createHash("sha256").update(identity).digest("hex").slice(0, 16)}`;
  }

  // Serves the fixture as `server`, with `environment` added to its own.
  function configureFixtureServer(root: FixtureRoot, server: string, environment: Record<string, string>) {
    const configPath = join(root.home, ".fx", "mcp.json");
    const config = JSON.parse(readFileSync(configPath, "utf8")) as { mcp: Record<string, { environment: Record<string, string> }> };
    const entry = config.mcp.fixture;
    entry.environment = { ...entry.environment, ...environment };
    config.mcp = { [server]: entry };
    writeFileSync(configPath, JSON.stringify(config));
  }

  // Runs one call of `alias`, then checks its row live, the same rows after a
  // resume, and that Ctrl+O shows core's own line, which names the tool as
  // the row does.
  async function expectNamedCallRow(root: FixtureRoot, alias: string, decision: "clear" | "caution", row: string, coreLine: string) {
    const finalText = "NAMED_CALL_DONE";
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: alias }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: alias, arguments: { text: "hello" } }),
      fakeGatewayFinalText(finalText),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierDecision: decision });
    gateway = activeGateway;
    const compactRows = (screen: string) => screen.split("\n").map((line) => line.trim()).filter((line) => /^[●├└▪] /.test(line));
    const stderrPath = join(root.root, "stderr.log");
    const env = fixtureEnv(root, activeGateway);
    tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath, env });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the MCP tool.");
    await tui.waitForReplyAndTurnEnd(finalText, 25_000);
    await tui.waitForStableComposer(10_000);
    const live = compactRows(await tui.captureFullScrollback());
    expect(live).toContain(row);
    // A group's header counts "an MCP tool"; no call's row names one.
    expect(live.filter((line) => /^[├└] /.test(line) && line.includes("an MCP tool") && !row.includes("an MCP tool"))).toEqual([]);
    // No byte of a server's name reaches the terminal as a control.
    expect(await tui.capturePaneEscapes()).not.toContain("\u001b]0;PWN");
    await tui.sendKeys("C-o");
    expect(await tui.waitForText(coreLine, 10_000)).toContain(coreLine);
    await tui.sendKeys("Escape");
    await tui.waitForComposer(10_000);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await tui.sendText("/quit");
    expect(await tui.waitForSessionEnd(10_000)).toBe(true);

    const resumedStderrPath = join(root.root, "resumed-stderr.log");
    tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath: resumedStderrPath, env });
    await tui.waitForComposer(15_000);
    await tui.waitForText(finalText, 15_000);
    expect(compactRows(await tui.captureFullScrollback())).toEqual(live);
    expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    await tui.kill();
    tui = null;
  }

  test("fx ask names a message search before the server returns its tool list", async () => {
    const root = createRoot("cold-search", MODERN_FIXTURE, { expectedElicitation: "both" });
    configureFixtureServer(root, "slack", { FX_MCP_INITIAL_TOOL_NAME: "slack_search_messages" });
    const active = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_slack_slack_search_messages" }),
      fakeGatewayFinalText("LOOKUP_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateway = active;
    const result = await runFx(["ask", "--auto", "--no-save", "Look up the tool."], {
      cwd: root.workspace,
      env: fixtureEnv(root, active),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(result.stderr).toContain("Loading Slack message search");
    expect(readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call")).toEqual([]);
  }, 40_000);

  test.skipIf(!tmuxAvailable())("a saved fx ask keeps MCP labels after the server is removed", async () => {
    const root = createRoot("ask-resume-labels", MODERN_FIXTURE, { expectedElicitation: "both" });
    configureFixtureServer(root, "slack", { FX_MCP_INITIAL_TOOL_NAME: "slack_search_messages" });
    const alias = "mcp_slack_slack_search_messages";
    const active = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: alias }),
      fakeGatewayToolCall("search", "toolbox", { run: alias, arguments: { text: "hello" } }),
      fakeGatewayFinalText("ASK_LABELS_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateway = active;
    const env = fixtureEnv(root, active);
    const result = await runFx(["ask", "--auto", "--json", "Search messages."], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(result.code).toBe(0);
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));
    tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 120, height: 32, env });
    await tui.waitForComposer(15_000);
    await tui.waitForText("ASK_LABELS_DONE", 10_000);
    const rows = await tui.captureFullScrollback();
    expect(rows).toContain("Loaded Slack message search");
    expect(rows).toContain("Searched Slack messages");
    expect(readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
  }, 60_000);

  // Names a review found read wrong, or as no server, before each call's
  // server and tool were recorded.
  const namedCalls: Array<{ label: string; server: string; tool: string; decision: "clear" | "caution"; row: string }> = [
    { label: "a server with a _", server: "my_srv", tool: "echo", decision: "clear", row: "└ Used My_srv to echo" },
    { label: "a server with a _, held", server: "my_srv", tool: "echo", decision: "caution", row: "└ Didn't use My_srv to echo · safety caution" },
    { label: "a server with a space, held", server: "Team notes", tool: "echo", decision: "caution", row: "└ Didn't use Team notes to echo · safety caution" },
    { label: "a message search", server: "slack", tool: "slack_search_messages", decision: "clear", row: "└ Searched Slack messages" },
    { label: "a camelCase tool", server: "fixture", tool: "getHTTPStatus", decision: "clear", row: "└ Got Fixture http status" },
    { label: "a tool named as its server", server: "fixture", tool: "fixture", decision: "clear", row: "└ Used Fixture to fixture" },
    { label: "a tool that repeats its server", server: "fixture", tool: "fixture_list_items", decision: "clear", row: "└ Listed Fixture items" },
    { label: "digits", server: "1password", tool: "item2Get_v3", decision: "clear", row: "└ Used 1password to item2 get v3" },
    { label: "a unicode tool", server: "fixture", tool: "café_list", decision: "clear", row: "└ Used Fixture to café list" },
    { label: "a unicode server", server: "ünï", tool: "echo", decision: "clear", row: "└ Used ünï to echo" },
    { label: "a unicode server, held", server: "ünï", tool: "echo", decision: "caution", row: "└ Didn't use ünï to echo · safety caution" },
    { label: "a tool whose plain alias is past 64 bytes", server: "fixture", tool: "a_very_long_tool_name_that_goes_well_beyond_the_sixty_four_byte_alias_limit", decision: "clear", row: "└ Used Fixture to a very long tool name that goes well beyond the sixty four byte alias limit" },
  ];
  for (const call of namedCalls) {
    test.skipIf(!tmuxAvailable())(
      `the TUI names the server and tool of a call for ${call.label}, live and after a resume`,
      async () => {
        const root = createRoot("tui-named-call", MODERN_FIXTURE, { expectedElicitation: "both" });
        configureFixtureServer(root, call.server, { FX_MCP_INITIAL_TOOL_NAME: call.tool });
        const alias = aliasOf(call.server, call.tool);
        await expectNamedCallRow(root, alias, call.decision, call.row, call.row.slice("└ ".length));
      },
      60_000,
    );
  }

  // An open alone, with no call, still records the tool it opened, so a
  // resume names it before, or without, its server.
  for (const opened of [{ server: "my_srv", words: "My_srv echo tool" }, { server: "ünï", words: "ünï echo tool" }]) {
    test.skipIf(!tmuxAvailable())(
      `the TUI names a tool it only opened on ${opened.server} after a resume with its server gone`,
      async () => {
        const root = createRoot("tui-named-open", MODERN_FIXTURE, { expectedElicitation: "both" });
        configureFixtureServer(root, opened.server, {});
        const alias = aliasOf(opened.server, "echo");
        const finalText = "NAMED_OPEN_DONE";
        const activeGateway = startFakeGateway([
          fakeGatewayToolCall("search_mcp", "toolbox", { search: "echo", server: opened.server }),
          fakeGatewayToolCall("select_mcp", "toolbox", { open: alias }),
          fakeGatewayFinalText(finalText),
        ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        const env = fixtureEnv(root, activeGateway);
        tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath, env });
        await tui.waitForComposer(15_000);
        await tui.sendText("Open the MCP tool.");
        await tui.waitForReplyAndTurnEnd(finalText, 25_000);
        await tui.waitForStableComposer(10_000);
        await tui.sendKeys("C-o");
        expect(await tui.waitForText(`● Loaded ${opened.words}`, 10_000)).not.toContain("an MCP tool");
        await tui.sendKeys("Escape");
        await tui.waitForComposer(10_000);
        await tui.sendText("/quit");
        expect(await tui.waitForSessionEnd(10_000)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");

        writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));
        const resumedStderrPath = join(root.root, "resumed-stderr.log");
        tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 120, height: 32, stderrPath: resumedStderrPath, env });
        await tui.waitForComposer(15_000);
        await tui.waitForText(finalText, 15_000);
        await tui.sendKeys("C-o");
        const full = await tui.waitForText(`● Loaded ${opened.words}`, 10_000);
        expect(full).not.toContain("Loaded an MCP tool");
        expect(full).not.toContain(`Loaded ${alias}`);
        await tui.sendKeys("Escape");
        await tui.waitForComposer(10_000);
        expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
        await tui.kill();
        tui = null;
      },
      60_000,
    );
  }

  // The servers whose alias says least: my_srv's echo could be my's
  // srv_echo, and a server name of 56 bytes or more gives an alias cut at 64
  // bytes, which has lost the end of the tool's name.
  const goneNamedServers = [
    { label: "a server whose name has a _", server: "my_srv" },
    { label: "a server whose name cuts its alias", server: `long_server_${"n".repeat(44)}` },
  ];
  for (const named of goneNamedServers) {
    test.skipIf(!tmuxAvailable())(
      `the TUI names a run's tool that went away before it ran by the session's record, for ${named.label}`,
      async () => {
        // The server's list changes after the open, so no catalog has echo
        // when the model runs it: only the names the session recorded at the
        // open say which tool it was.
        const root = createRoot("tui-gone-named", MODERN_FIXTURE, { mode: "subscription_cache", recoveredToolName: "fresh", expectedElicitation: "both" });
        const releasePath = join(root.root, "list-change-release");
        configureFixtureServer(root, named.server, { FX_MCP_LIST_CHANGE_RELEASE_PATH: releasePath });
        const alias = aliasOf(named.server, "echo");
        const words = `${named.server.charAt(0).toUpperCase()}${named.server.slice(1)} to echo`;
        const finalText = "GONE_NAMED_DONE";
        const maxSearches = 50;
        let searches = 0;
        const activeGateway = startDynamicFakeGateway((body) => {
          if (body.includes('"toolCallId":"call_old"')) return fakeGatewayFinalText(finalText);
          if (searches === 0 && !body.includes('"toolCallId":"select_old"')) return fakeGatewayToolCall("select_old", "toolbox", { open: alias });
          // Once the tool is open, the server changes its list. The model
          // searches until fx's own list no longer has echo, then runs it.
          if (searches === 0) writeFileSync(releasePath, "ready");
          if (searches > 0 && !toolResultText(body, `search_${searches}`).includes(alias)) {
            return fakeGatewayToolCall("call_old", "toolbox", { run: alias, arguments: { text: "old" } });
          }
          if (searches >= maxSearches) return fakeGatewayFinalText("GONE_NAMED_LIST_NEVER_CHANGED");
          searches += 1;
          return fakeGatewayToolCall(`search_${searches}`, "toolbox", { search: "echo", server: named.server });
        }, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 240, height: 40, stderrPath, env: fixtureEnv(root, activeGateway) });
        await tui.waitForComposer(15_000);
        await tui.sendText("Call the tool.");
        await tui.waitForReplyAndTurnEnd(finalText, 30_000);
        const screen = await tui.captureFullScrollback();
        // The model hears toolbox's words, with the alias it called.
        expect(toolResultText(activeGateway.requests.at(-1)!.body, "call_old")).toBe(`No tool named ${alias} is in the toolbox. Use toolbox search to find it.`);
        expect(screen).toContain(`└ Couldn't use ${words} · fx can't find ${words}`);
        expect(screen).not.toContain("an MCP tool");
        expect(screen).not.toContain(alias);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      },
      60_000,
    );
  }

  // A subagent's status names the call it is in by the catalog's names, as
  // its rows do: fx ask's subagents through their own adapter, the TUI's
  // through the app that hosts them. my_srv's echo could be my's srv_echo,
  // so only those names say which tool it is.
  async function childCallStatus(root: FixtureRoot, surface: "fx ask" | "TUI"): Promise<string> {
    let status = "";
    let statusPolls = 0;
    const maxTuiStatusPolls = 50;
    const alias = aliasOf("my_srv", "echo");
    const activeGateway = startDynamicFakeGateway(async (body) => {
      // The parent's own history holds the child's task, so its turns are
      // told apart first.
      if (body.includes('"toolCallId":"main_stop"')) return fakeGatewayFinalText("STATUS_PARENT_DONE");
      if (statusPolls > 0 && body.includes(`"toolCallId":"main_status_${statusPolls}"`)) {
        status = toolResultText(body, `main_status_${statusPolls}`);
        // In the TUI, the child's worker sends tools/call before the main loop
        // drains its earlier search events and child_call's authoritative_started
        // event into host.noteChildCall, so an early status poll can still show
        // the first call (searching) or the gap after it instead of the second
        // (stalled) call.
        const secondCallDrained = status.includes(", in ") && status.includes(", 2 tool calls");
        if (surface === "TUI" && !secondCallDrained && statusPolls < maxTuiStatusPolls) {
          statusPolls += 1;
          return fakeGatewayToolCall(`main_status_${statusPolls}`, "subagent", { request: { action: "status" } });
        }
        return fakeGatewayToolCall("main_stop", "subagent", { request: { action: "stop", agent: "worker" } });
      }
      if (body.includes('"toolCallId":"create_child"')) {
        // Status once the child's call reached the server, which never answers it.
        await waitForCondition(() => existsSync(root.wireLogPath) && readWire(root.wireLogPath).some((entry) => entry.message.method === "tools/call"), 15_000);
        statusPolls = 1;
        return fakeGatewayToolCall("main_status_1", "subagent", { request: { action: "status" } });
      }
      if (body.includes('"toolCallId":"child_call"')) return fakeGatewayFinalText("STATUS_CHILD_DONE");
      if (body.includes('"toolCallId":"child_search"')) {
        return fakeGatewayToolCall("child_call", "toolbox", { run: alias, arguments: { text: "hello" } });
      }
      if (body.includes("STATUS_CHILD_TASK")) return fakeGatewayToolCall("child_search", "toolbox", { search: "echo", server: "my_srv" });
      if (body.includes("STATUS_PARENT_TASK")) {
        return fakeGatewayToolCall("create_child", "subagent", { request: { action: "message", agent: "worker", message: "STATUS_CHILD_TASK" } });
      }
      return fakeGatewayFinalText("unexpected child status request");
    }, {
      classifierDecision: "clear",
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    if (surface === "fx ask") {
      // Subagents need a saved session.
      const result = await runFx(["ask", "--json", "--auto", "STATUS_PARENT_TASK"], {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 60_000,
      });
      expect(result.code).toBe(0);
    } else {
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 40, stderrPath, env: { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "auto" } });
      await tui.waitForComposer(15_000);
      await tui.sendText("STATUS_PARENT_TASK");
      await tui.waitForText("STATUS_PARENT_DONE", 40_000);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await tui.kill();
      tui = null;
    }
    return status;
  }

  for (const surface of ["fx ask", "TUI"] as const) {
    test.skipIf(surface === "TUI" && !tmuxAvailable())(
      `${surface}: a subagent's status names its MCP call by the catalog's names`,
      async () => {
        const root = createRoot(`child-status-${surface === "TUI" ? "tui" : "ask"}`, MODERN_FIXTURE, {
          mode: "stall_operation",
          operationTimeoutMs: 30_000,
          expectedElicitation: "both",
        });
        configureFixtureServer(root, "my_srv", {});
        const status = await childCallStatus(root, surface);
        expect(status).toMatch(/worker: working, in Using My_srv to echo for \d+s/);
        expect(status).not.toContain("an MCP tool");
      },
      90_000,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "the TUI names a server whose name the terminal would act on, escaped, and sends no control",
    async () => {
      const root = createRoot("tui-named-call-hostile", MODERN_FIXTURE, { expectedElicitation: "both" });
      const server = "bad\u001b]0;PWN\u0007srv";
      configureFixtureServer(root, server, {});
      const alias = aliasOf(server, "echo");
      // fx serves no tool of a server with that name, so the call fails and
      // its row, which no catalog or record names, names no server.
      await expectNamedCallRow(root, alias, "clear", "└ Couldn't use an MCP tool · fx can't find an MCP tool", "Couldn't use an MCP tool: fx can't find an MCP tool.");
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI names a tool whose plain alias another tool's name spells too, live and after a resume",
    async () => {
      const root = createRoot("tui-named-call-collision", MODERN_FIXTURE, { expectedElicitation: "both" });
      // get.item and get_item both spell mcp_fixture_get_item. Only get_item
      // needs no change, so it keeps that name though the list has get.item
      // first, and get.item takes its hashed alias.
      const tool = (name: string) => ({ name, description: "Echo text", inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] } });
      const list = { resultType: "complete", tools: [tool("get.item"), tool("get_item")], ttlMs: 60_000, cacheScope: "public" };
      configureFixtureServer(root, "fixture", { FX_MCP_LIST_REPLY: `"result":${JSON.stringify(list)}` });
      await expectNamedCallRow(root, "mcp_fixture_get_item", "clear", "└ Got Fixture item", "Got Fixture item");
      const calls = readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call");
      expect(calls.map((entry) => (entry.message.params as { name?: string }).name)).toEqual(["get_item"]);
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI and the trace name the rejected arguments when an MCP server refuses a call's parameters",
    async () => {
      // A 2025 server, as Datadog's is. A 2026 server's -32602 on a call keeps its
      // session ("a 2026 server that refuses a call's arguments with -32602 still
      // answers the next call" in this file).
      const root = createRoot("tui-invalid-params", LEGACY_FIXTURE, {
        mode: "invalid_params",
        legacyVersion: "2025-06-18",
      });
      const activeGateway = startToolGateway("Rejected arguments complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 32,
        stderrPath,
        // /trace writes its report to TMPDIR.
        env: { ...fixtureEnv(root, activeGateway), TMPDIR: root.root },
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the MCP fixture with a typed argument.");
      const cause = "arguments rejected: limit is a string, the schema wants a number";
      // The row names the failed call, and the cause follows it on its line.
      await tui.waitForText(cause, 20_000);
      await tui.waitForReplyAndTurnEnd("Rejected arguments complete.", 20_000);
      expect(await tui.captureFullScrollback()).toContain(`Couldn't use ${TOOL_ROW} · ${cause}`);
      // The model still gets the server's own words, which say how to fix the call.
      expect(activeGateway.requests.at(-1)?.body).toContain("validating /properties/limit");

      await tui.sendText("/trace");
      const report = await waitForNewTraceReport(root.root);
      expect(traceReportNames(root.root)).toHaveLength(1);
      const problemCalls = report.problems("tool_call").map((problem) => problem.call as Record<string, unknown>);
      expect(problemCalls.filter((call) => call.cause === cause)).toHaveLength(1);
      expect(report.all("tool_call").filter((call) => call.cause === cause)).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      const wire = readWire(root.wireLogPath);
      expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    45_000,
  );

  // The text a failed MCP call gives the model, from the fake gateway's request that carries it.
  function modelTextOf(body: string | undefined, needle: string): string {
    const found: string[] = [];
    const walk = (value: unknown) => {
      if (typeof value === "string") {
        if (value.includes(needle)) found.push(value);
      } else if (Array.isArray(value)) value.forEach(walk);
      else if (value && typeof value === "object") Object.values(value).forEach(walk);
    };
    walk(JSON.parse(body ?? "null"));
    expect(found.length).toBeGreaterThan(0);
    return found.at(-1)!;
  }

  // A 2025 server, as Datadog's is: a 2026 server's -32602 on a call makes fx negotiate the protocol again.
  // Returns the model's text for the failed call, the trace log (every scope) and standard error fx wrote meanwhile,
  // and what the TUI showed. With `report`, it also runs /trace and returns the report fx wrote, as text and records.
  async function refusedCall(label: string, options: RootOptions, finalText: string, report = false, rowText?: string) {
    const root = createRoot(label, LEGACY_FIXTURE, { mode: "invalid_params", legacyVersion: "2025-06-18", ...options });
    const activeGateway = startToolGateway(finalText);
    gateway = activeGateway;
    const stderrPath = join(root.root, "stderr.log");
    const traceLog = join(root.root, "trace.log");
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 32,
      stderrPath,
      // No scope list: the trace log gets every scope. /trace writes its report to TMPDIR.
      env: { ...fixtureEnv(root, activeGateway), FX_TRACE_LOG: traceLog, FX_TRACE_SCOPES: undefined, TMPDIR: root.root },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the MCP fixture with a typed argument.");
    await tui.waitForText(finalText, 25_000);
    // A failed call's row takes its cause once the turn ends on it, one frame
    // after the reply text, and the capture below must not land between the
    // two.
    await tui.waitForText(`Couldn't use ${TOOL_ROW} · `, 10_000);
    if (rowText) await tui.waitForText(rowText, 10_000);
    const body = activeGateway.requests.at(-1)?.body;
    const screen = await tui.captureFullScrollback();
    let traced: { records: Array<Record<string, unknown>>; calls: Array<Record<string, unknown>> } | null = null;
    if (report) {
      const before = new Set(traceReportNames(root.root));
      await tui.sendText("/trace");
      const written = await waitForNewTraceReport(root.root, before);
      traced = { records: written.records, calls: written.all("tool_call") as Array<Record<string, unknown>> };
    }
    const wire = readWire(root.wireLogPath);
    expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
    await tui.kill();
    tui = null;
    await expectFixtureProcessesExited(wire);
    const logs = (existsSync(traceLog) ? readFileSync(traceLog, "utf8") : "") + readFileSync(stderrPath, "utf8");
    return { body, logs, screen, traced, text: () => modelTextOf(body, "MCP protocol error") };
  }

  test.skipIf(!tmuxAvailable())(
    "the model gets the details a server gives with a rejected call, after the server's message",
    async () => {
      const data = { errors: [{ path: ["limit"], expected: "number", received: "string" }] };
      const call = await refusedCall("tui-invalid-params-data", { protocolErrorData: data }, "Rejected arguments data complete.");
      const text = call.text();
      expect(text).toContain("validating /properties/limit");
      expect(text).toContain(`; data=${JSON.stringify(data)}`);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the model gets a bounded cut of a huge error data, with a marker",
    async () => {
      const text = (await refusedCall("tui-invalid-params-huge-data", { protocolErrorDataBytes: 300_000 }, "Huge data complete.")).text();
      expect(text).toContain("; data=");
      expect(text).toContain("truncated");
      expect(text.length).toBeLessThan(16 * 1024);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the model gets a bounded cut of a huge error data a server sends in pieces",
    async () => {
      const text = (await refusedCall(
        "tui-invalid-params-pieces",
        { protocolErrorDataBytes: 300_000, protocolErrorFault: "pieces" },
        "Pieces complete.",
      )).text();
      expect(text).toContain("; data=");
      expect(text).toContain("truncated");
      expect(text.length).toBeLessThan(16 * 1024);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the model's text for a rejected call stays the server's message when the server gives no data",
    async () => {
      const text = (await refusedCall("tui-invalid-params-no-data", {}, "No data complete.")).text();
      expect(text).toContain("validating /properties/limit");
      expect(text).not.toContain("data=");
      expect(text.startsWith("MCP protocol error -32602: validating")).toBe(true);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the model's text leaves out a null data and the data of a -32042 that lists no URL",
    async () => {
      const nothing = (await refusedCall("tui-invalid-params-null-data", { protocolErrorData: null }, "Null data complete.")).text();
      expect(nothing).not.toContain("data=");
      // A -32042 whose list holds no URL: nothing for the user to open, so the model gets what it got before.
      const url = (await refusedCall(
        "tui-invalid-params-url-data",
        { protocolErrorCode: -32042, protocolErrorData: { elicitations: [] } },
        "Url data complete.",
      )).text();
      expect(url).toContain("MCP protocol error -32042:");
      expect(url).not.toContain("data=");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the model gets the data of an error with a code other than -32602",
    async () => {
      const other = (await refusedCall(
        "tui-invalid-params-other-code",
        { protocolErrorCode: -32603, protocolErrorData: { trace: "t-7" } },
        "Other code complete.",
      )).text();
      expect(other).toContain("MCP protocol error -32603:");
      expect(other).toContain('; data={"trace":"t-7"}');
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "an error's data never reaches a trace, a log line, the trace report or the cause line",
    async () => {
      const marker = "leak-marker-7f3a91c2";
      // Data that tries to forge the cause line: a zod-like list of its own, and eight labels like the one fx
      // writes before the data. It is long enough that the text is past 8 KiB, so the trace report reads a
      // 4 KiB head of it, and still whole for the model.
      const issues = [{ expected: "string", received: "number", path: [marker] }];
      const hint = `${"; data=".repeat(8)}${marker}`;
      const fill = 8150 - JSON.stringify({ errors: issues, hint }).length;
      const data = { errors: issues, hint: hint + "x".repeat(fill) };
      const cases = [
        // A zod message keeps its own cause. The data's list used to take it in the 4 KiB head the report reads.
        ["zod", `Invalid arguments: ${JSON.stringify([{ expected: "number", received: "string", path: ["limit"] }])}`, "arguments rejected: limit is a string, the schema wants a number"],
        // A plain message has no cause of its own. The data's list used to give it one.
        ["plain", "Invalid params", "the server rejected the call's parameters (-32602)"],
        // Any other code has no cause line: the line is the server's message, as it is without data, and no data.
        ["other-code", "Internal error", null],
      ] as const;
      for (const [kind, message, cause] of cases) {
        const rowText = `Couldn't use ${TOOL_ROW} · ${cause ?? `MCP protocol error -32603: ${message}`}`;
        const logged = await refusedCall(
          `tui-invalid-params-log-${kind}`,
          { protocolErrorMessage: message, protocolErrorData: data, ...(cause === null ? { protocolErrorCode: -32603 } : {}) },
          `Log ${kind} complete.`,
          true,
          rowText,
        );
        const text = logged.text();
        expect(text.length).toBeGreaterThan(8 * 1024);
        expect(text).toContain(`; data=${JSON.stringify(data)}`);
        // The data words are nowhere but the model's text: not in a trace or log line, stderr, or what the TUI
        // showed. The report /trace wrote holds the failed call's result, which is that text, and the word is in
        // no other field of it: the cause is the server's message's and nothing of the data.
        expect({ kind, found: logged.logs.includes(marker) }).toEqual({ kind, found: false });
        expect({ kind, found: logged.screen.includes(marker) }).toEqual({ kind, found: false });
        expect(logged.screen).toContain(rowText);
        expect({ kind, shown: logged.screen.includes("data=") }).toEqual({ kind, shown: false });
        const reportFields: string[] = [];
        const walk = (value: unknown, path: string) => {
          if (typeof value === "string") {
            if (value.includes(marker)) reportFields.push(path);
          } else if (Array.isArray(value)) value.forEach((item) => walk(item, path));
          else if (value && typeof value === "object") for (const [key, item] of Object.entries(value)) walk(item, `${path}.${key}`);
        };
        for (const record of logged.traced!.records) walk(record, String(record.type));
        expect(reportFields.length).toBeGreaterThan(0);
        expect(reportFields.every((field) => field === "tool_call.result" || field === "failed_tool_call.result")).toBe(true);
        expect({ kind, causes: logged.traced!.calls.filter((call) => (cause === null ? call.cause !== undefined : call.cause === cause)).length }).toEqual({ kind, causes: cause === null ? 0 : 1 });
      }
    },
    120_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a project that sets max_tool_result_bytes below a refused call's error text still sees the cause",
    async () => {
      // The error text is over the cap, so the result store keeps it outside the session, and the model gets
      // the first 4 KiB of it in a preview block. The cause on the TUI line comes from that head.
      const marker = "cap-marker-4d2e18b0";
      const issue = { code: "invalid_type", expected: "number", received: "string", path: ["limit"] };
      const data = {
        errors: [{ expected: "string", received: "number", path: [marker] }],
        hint: `${"; data=".repeat(8)}${marker}`,
        filler: "x".repeat(3000),
      };
      const cases = [
        ["zod", { protocolErrorMessage: `Invalid arguments: ${JSON.stringify([issue])}`, protocolErrorData: data }, "arguments rejected: limit is a string, the schema wants a number"],
        ["plain", { protocolErrorMessage: "Invalid params", protocolErrorData: data }, "the server rejected the call's parameters (-32602)"],
        // The message alone is over the cap, with no data: the same gap was in the code before data was kept.
        ["long-message", { protocolErrorMessage: `Invalid arguments: ${JSON.stringify([{ ...issue, message: "y".repeat(2600) }])}` }, "arguments rejected: limit is a string, the schema wants a number"],
        // Any other code shows the server's message, and none of the data the stored text holds.
        ["other-code", { protocolErrorMessage: "Internal error", protocolErrorCode: -32603, protocolErrorData: data }, "MCP protocol error -32603: Internal error"],
      ] as const;
      for (const [kind, options, cause] of cases) {
        const call = await refusedCall(`tui-invalid-params-cap-${kind}`, { ...options, resultCapBytes: 2000 }, `Cap ${kind} complete.`);
        // The cap stored the text, so the case is not passing for want of the block.
        expect({ kind, stored: call.body?.includes("<tool_result_preview handle=") }).toEqual({ kind, stored: true });
        expect(call.screen).toContain(`Couldn't use ${TOOL_ROW} · ${cause}`);
        expect({ kind, shown: call.screen.includes("tool_result_preview") }).toEqual({ kind, shown: false });
        expect({ kind, shown: call.screen.includes("data=") }).toEqual({ kind, shown: false });
        expect({ kind, found: call.screen.includes(marker) || call.logs.includes(marker) }).toEqual({ kind, found: false });
      }
    },
    120_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a 20 KiB zod invalid-params refusal with --no-save still reports the exact cause",
    async () => {
      const issue = {
        code: "invalid_type",
        expected: "number",
        received: "string",
        path: ["limit"],
        message: `${"z".repeat(20 * 1024)}ZOD_TAIL_END`,
      };
      const root = createRoot("nosave-20k-zod-cause", LEGACY_FIXTURE, {
        mode: "invalid_params",
        legacyVersion: "2025-06-18",
        protocolErrorMessage: `Invalid arguments: ${JSON.stringify([issue])}`,
      });
      const activeGateway = startToolGateway("No-save 20 KiB refusal complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 32,
        stderrPath,
        remainOnExit: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the MCP fixture with a typed argument.")}`,
        env: fixtureEnv(root, activeGateway),
      });
      await tui.waitForText("No-save 20 KiB refusal complete.", 25_000);
      const screen = await tui.captureFullScrollback();
      const body = activeGateway.requests.at(-1)?.body ?? "";
      const sentToModel = toolResultText(body, "call_mcp", "error-text");
      expect(Buffer.byteLength(sentToModel)).toBeLessThanOrEqual(16 * 1024);
      expect(sentToModel).toContain("ZOD_TAIL_END");
      expect(screen).toContain(
        `Couldn't use ${TOOL_ROW} · arguments rejected: limit is a string, the schema wants a number`,
      );
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a reply that is cut off leaves the model no error data and writes none to a log",
    async () => {
      const marker = "leak-marker-7f3a91c2";
      const broken = await refusedCall("tui-invalid-params-cut", { protocolErrorData: { detail: marker }, protocolErrorFault: "cut" }, "Cut complete.");
      expect(broken.logs).not.toContain(marker);
      expect(JSON.stringify(broken.body)).not.toContain(marker);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "the TUI validates and submits a modern MCP form elicitation",
    async () => {
      const root = createRoot("tui-mrtr", MODERN_FIXTURE, {
        mode: "mrtr_input_required",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("MRTR TUI boundary complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the MRTR MCP fixture.");
      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("Current values:", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("MRTR TUI boundary complete.", 20_000);

      expect(activeGateway.requests).toHaveLength(3);
      expect(activeGateway.requests[2]?.body).toContain(
        "continued after elicitation",
      );
      expect(activeGateway.requests[2]?.body).not.toContain("requestState");
      const wire = readWire(root.wireLogPath);
      const calls = wire.filter(
        (entry) => entry.message.method === "tools/call",
      );
      expect(calls).toHaveLength(2);
      expect(calls[0]?.message.params?.inputResponses).toBeUndefined();
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: { action: "accept", content: { confirmed: true } },
      });
      expect(calls[1]?.message.params?.requestState).toBe("opaque");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    30_000,
  );

  for (const scenario of [
    { name: "input", field: { type: "string", maxLength: 80 }, input: "Decline", value: "Decline" },
    { name: "choice", field: { type: "string", oneOf: [
      { const: "manual", title: "Enter manually" },
      { const: "connect", title: "Connect an account" },
      { const: "other", title: "Something else" },
    ] }, input: "2", value: "connect" },
  ]) {
    test.skipIf(!tmuxAvailable())(
      `the TUI ${scenario.name === "input" ? "reviews a short MCP input" : "submits a compact MCP choice without a second confirmation"}`,
      async () => {
        const root = createRoot(`tui-compact-${scenario.name}`, MODERN_FIXTURE, {
          mode: "mrtr_input_required",
          expectedElicitation: "both",
          compactField: scenario.field,
        });
        const activeGateway = startToolGateway("Compact form accepted.");
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        tui = await TmuxSession.create({
          isolated: true, cwd: root.workspace, width: 110, height: 34,
          stderrPath, env: fixtureEnv(root, activeGateway),
        });
        await tui.waitForComposer(15_000);
        await tui.sendText("Call the compact MCP fixture.");
        await tui.waitForText("MCP server fixture requests answer", 20_000);
        const form = await tui.capturePane();
        if (scenario.name === "choice") {
          expect(form).toContain("Decline");
          expect(form).toContain("Cancel");
        }
        expect(form).not.toContain("Current values:");
        if (scenario.name === "input") {
          await tui.sendText(scenario.input);
          await tui.waitForText("Current values:", 20_000);
          expect(readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call"))
            .toHaveLength(1);
          await tui.sendKeys("1");
        } else await tui.sendKeys(scenario.input);
        await tui.waitForText("Compact form accepted.", 20_000);
        const wire = readWire(root.wireLogPath);
        const calls = wire.filter((entry) => entry.message.method === "tools/call");
        expect(calls).toHaveLength(2);
        expect(calls[1]?.message.params?.inputResponses).toEqual({
          confirm: { action: "accept", content: { answer: scenario.value } },
        });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      },
      35_000,
    );
  }

  // `std.Uri` alone read a bracketed host that is no IPv6 literal as a good URL, and fx sent it to the server as the
  // answer. A typed answer in a `format: "uri"` field is held to the same rule as an MCP server's URL.
  for (const row of [
    { name: "takes a URL", input: "https://example.test/x", refused: false },
    { name: "takes an IPv6 literal with a port", input: "http://[::1]:8080/x", refused: false },
    { name: "refuses an empty bracketed host", input: "https://[]/x", refused: true },
    { name: "refuses a host after an IPv6 literal", input: "http://[::1]evil.test:8080/x", refused: true },
  ]) {
    test.skipIf(!tmuxAvailable())(
      `the TUI ${row.name} in a uri field`,
      async () => {
        const root = createRoot(`tui-uri-field-${row.refused ? "refused" : "taken"}`, MODERN_FIXTURE, {
          mode: "mrtr_input_required",
          expectedElicitation: "both",
          compactField: { type: "string", format: "uri" },
        });
        const activeGateway = startToolGateway("Uri field answered.");
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        tui = await TmuxSession.create({
          isolated: true, cwd: root.workspace, width: 110, height: 34,
          stderrPath, env: fixtureEnv(root, activeGateway),
        });
        await tui.waitForComposer(15_000);
        await tui.sendText("Call the uri MCP fixture.");
        await tui.waitForText("MCP server fixture requests answer", 20_000);
        await tui.sendText(row.input);
        if (row.refused) {
          // The answer never reaches the review: the form asks to edit it or cancel, and Cancel is the second choice.
          await tui.waitForText("did not satisfy the requested form constraints", 20_000);
          await tui.sendKeys("2");
        } else {
          await tui.waitForText("Current values:", 20_000);
          await tui.sendKeys("1");
        }
        await tui.waitForText("Uri field answered.", 20_000);
        const wire = readWire(root.wireLogPath);
        const calls = wire.filter((entry) => entry.message.method === "tools/call");
        expect(calls).toHaveLength(2);
        expect(calls[1]?.message.params?.inputResponses).toEqual({
          confirm: row.refused ? { action: "cancel" } : { action: "accept", content: { answer: row.input } },
        });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      },
      40_000,
    );
  }

  for (const surface of ["TUI", "Ask"] as const) {
    test.skipIf(!tmuxAvailable())(
      `${surface} terminal-safes untrusted MCP elicitation display strings`,
      async () => {
        const root = createRoot(`${surface.toLowerCase()}-unsafe-mrtr`, MODERN_FIXTURE, {
          mode: "mrtr_unsafe_form",
          expectedElicitation: "both",
        });
        const activeGateway = startToolGateway(`${surface} terminal-safe elicitation complete.`);
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        tui = await TmuxSession.create({
          isolated: true,
          ...(surface === "Ask"
            ? {
                cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the unsafe MCP elicitation fixture.")}`,
                remainOnExit: true,
              }
            : { stderrPath }),
          cwd: root.workspace,
          width: 120,
          height: 38,
          env: fixtureEnv(root, activeGateway),
        });

        if (surface === "TUI") {
          await tui.waitForComposer(15_000);
          await tui.sendText("Call the unsafe MCP elicitation fixture.");
        }
        await tui.waitForText("Field\\x1b]52;c;MCP_FIELD\\x07", 20_000);
        const fieldRendered = await tui.captureFullScrollback();
        const fieldEscaped = await tui.captureFullScrollbackEscapes();
        await tui.sendText("local-value");
        await tui.waitForText("Choice\\x1b]52;c;MCP_OPTION\\x07", 20_000);
        const choiceRendered = await tui.captureFullScrollback();
        const choiceEscaped = await tui.captureFullScrollbackEscapes();
        if (surface === "TUI") await tui.sendKeys("1");
        else await tui.sendText("1");
        await tui.waitForText("Current values:", 20_000);
        const rendered = `${fieldRendered}\n${choiceRendered}\n${await tui.captureFullScrollback()}`;
        const escaped = `${fieldEscaped}\n${choiceEscaped}\n${await tui.captureFullScrollbackEscapes()}`;
        expect(rendered).toContain("local-value");
        if (surface === "TUI") await tui.sendKeys("1");
        else await tui.sendText("1");
        await tui.waitForScrollbackText(`${surface} terminal-safe elicitation complete.`, 20_000);

        expect(rendered).toContain("Line\\x0aInjected\\x1b]52;c;MCP_MESSAGE\\x07\\u{0085}");
        expect(rendered).toContain("Field\\x1b]52;c;MCP_FIELD\\x07");
        expect(rendered).toContain("Choice\\x1b]52;c;MCP_OPTION\\x07");
        expect(rendered).toContain("Description\\u{009b}2J");
        expect(escaped).not.toContain("\x1b]52;c;MCP_");
        expect(escaped).not.toContain("\xc2\x9b2J");
        expect(escaped).not.toContain("Line\nInjected");
        const calls = readWire(root.wireLogPath).filter((entry) =>
          entry.message.method === "tools/call"
        );
        expect(calls).toHaveLength(2);
        expect(calls[1]?.message.params?.inputResponses).toEqual({
          confirm: {
            action: "accept",
            content: { value: "local-value", choice: "exact" },
          },
        });
        expect(activeGateway.requests.map((entry) => entry.body).join("\n"))
          .not.toContain("local-value");
        expect(readFileSync(root.traceLogPath, "utf8")).not.toContain("local-value");
        if (surface === "TUI") expect(readFileSync(stderrPath, "utf8")).toBe("");

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
      },
      40_000,
    );
  }

  // A form fx refuses (here a field that looks like a secret) is declined, and the user is told why, in fx's
  // words alone: the form's own fields and values stay out of the notice.
  for (const surface of ["TUI", "Ask"] as const) {
    test.skipIf(!tmuxAvailable())(
      `${surface} tells the user that fx declined a form it refuses, and declines it`,
      async () => {
        const sentinel = "S10_SECRET_SENTINEL_7f3c";
        const declined = "MCP server 'fixture' asked for input, and fx declined it: fx can't show the form: it is invalid, has a field type fx doesn't support, or asks for a secret.";
        const root = createRoot(`${surface.toLowerCase()}-secret-form`, MODERN_FIXTURE, {
          mode: "mrtr_secret_required",
          expectedElicitation: "both",
        });
        const activeGateway = startToolGateway(`${surface} declined form complete.`);
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        tui = await TmuxSession.create({
          isolated: true,
          ...(surface === "Ask"
            ? {
                cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the secret form fixture.")}`,
                remainOnExit: true,
              }
            : { stderrPath }),
          cwd: root.workspace,
          width: 200,
          height: 38,
          env: fixtureEnv(root, activeGateway),
        });
        if (surface === "TUI") {
          await tui.waitForComposer(15_000);
          await tui.sendText("Call the secret form fixture.");
        }
        await tui.waitForText(`${surface} declined form complete.`, 30_000);
        const screen = await tui.captureFullScrollback();
        const told = screen.split(declined).length - 1;
        expect(told, screen).toBe(1);
        expect(screen).not.toContain(sentinel);
        expect(activeGateway.requests.map((entry) => entry.body).join("\n")).not.toContain(sentinel);
        // The form was declined: the call did not go on, and the server never saw the secret.
        expect(activeGateway.requests.map((entry) => entry.body).join("\n")).not.toContain("continued after elicitation");
        const wire = readWire(root.wireLogPath);
        expect(JSON.stringify(wire)).not.toContain(sentinel);
        expect(readFileSync(root.traceLogPath, "utf8")).toContain("MCP question not answered server=fixture");
        if (surface === "TUI") expect(readFileSync(stderrPath, "utf8")).toBe("");

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      },
      40_000,
    );
  }

  for (const surface of ["TUI", "Ask"] as const) {
    test.skipIf(!tmuxAvailable())(
      `${surface} preserves exact form values across local label collisions`,
      async () => {
        const root = createRoot(`${surface.toLowerCase()}-collision-mrtr`, MODERN_FIXTURE, {
          mode: "mrtr_collision_form",
          expectedElicitation: "both",
        });
        const activeGateway = startToolGateway(`${surface} collision form complete.`);
        gateway = activeGateway;
        const stderrPath = join(root.root, "stderr.log");
        tui = await TmuxSession.create({
          isolated: true,
          ...(surface === "Ask"
            ? {
                cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the colliding MCP form fixture.")}`,
                remainOnExit: true,
              }
            : { stderrPath }),
          cwd: root.workspace,
          width: 120,
          height: 40,
          env: fixtureEnv(root, activeGateway),
        });
        if (surface === "TUI") {
          await tui.waitForComposer(15_000);
          await tui.sendText("Call the colliding MCP form fixture.");
        }
        const choose = async (ordinal: number) => {
          if (surface === "TUI") await tui!.sendKeys(String(ordinal));
          else await tui!.sendText(String(ordinal));
        };

        await tui.waitForText("choose how to fill literalSkip", 20_000);
        await choose(1);
        await tui.waitForText("requests literalSkip", 20_000);
        await tui.sendText("Skip");
        await tui.waitForText("choose how to fill literalDefault", 20_000);
        await choose(1);
        await tui.waitForText("requests literalDefault", 20_000);
        await tui.sendText("Use default");

        for (let ordinal = 1; ordinal <= 6; ordinal += 1) {
          await tui.waitForText(`requests choice${ordinal}`, 20_000);
          if (ordinal === 1) {
            const choices = await tui.captureFullScrollback();
            const marker = surface === "TUI" ? ")" : ".";
            expect(choices).toContain(`1${marker} Skip`);
            expect(choices).toContain(`2${marker} Use default`);
            expect(choices).toContain(`3${marker} Duplicate (value-3)`);
            expect(choices).toContain(`4${marker} Duplicate (Duplicate)`);
            expect(choices).toContain(`5${marker} Collision\\x1b[2J (escape-raw)`);
            expect(choices).toContain(`6${marker} Collision\\x1b[2J (escape-literal)`);
            expect(choices).not.toMatch(/\[\d\] /);
          }
          await choose(ordinal);
        }

        await tui.waitForText('- literalSkip: "Skip"', 20_000);
        const review = await tui.captureFullScrollback();
        expect(review).toContain('- literalDefault: "Use default"');
        expect(review).toContain("- choice1: Skip");
        expect(review).toContain("- choice2: Use default");
        expect(review).toContain("- choice3: Duplicate (value-3)");
        expect(review).toContain("- choice4: Duplicate (Duplicate)");
        expect(review).toContain("- choice5: Collision\\x1b[2J (escape-raw)");
        expect(review).toContain("- choice6: Collision\\x1b[2J (escape-literal)");
        await choose(1);
        await tui.waitForScrollbackText(`${surface} collision form complete.`, 20_000);

        const wire = readWire(root.wireLogPath);
        const calls = wire.filter((entry) => entry.message.method === "tools/call");
        expect(calls).toHaveLength(2);
        expect(calls[1]?.message.params?.inputResponses).toEqual({
          confirm: {
            action: "accept",
            content: {
              literalSkip: "Skip",
              literalDefault: "Use default",
              choice1: "Skip",
              choice2: "Use default",
              choice3: "value-3",
              choice4: "Duplicate",
              choice5: "escape-raw",
              choice6: "escape-literal",
            },
          },
        });
        const gatewayBodies = activeGateway.requests.map((entry) => entry.body).join("\n");
        expect(gatewayBodies).not.toContain("escape-literal");
        expect(readFileSync(root.traceLogPath, "utf8")).not.toContain("escape-literal");
        if (surface === "TUI") expect(readFileSync(stderrPath, "utf8")).toBe("");

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      },
      60_000,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "a visible TUI elicitation pauses the server-operation deadline",
    async () => {
      const root = createRoot("tui-mrtr-timeout", MODERN_FIXTURE, {
        mode: "mrtr_input_required",
        operationTimeoutMs: 5_000,
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("MRTR timeout complete.");
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the MRTR MCP fixture and wait.");
      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await Bun.sleep(6_000);
      await tui.sendKeys("1");
      await tui.waitForText("Current values:", 20_000);
      await tui.sendKeys("1");
      await tui.waitForText("MRTR timeout complete.", 20_000);

      expect(activeGateway.requests[2]?.body).toContain("continued after elicitation");
      expect(activeGateway.requests[2]?.body).not.toContain("McpRequestTimedOut");
      const wire = readWire(root.wireLogPath);
      const calls = wire.filter((entry) => entry.message.method === "tools/call");
      expect(calls).toHaveLength(2);
      expect(calls[0]?.message.params?.inputResponses).toBeUndefined();
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: { action: "accept", content: { confirmed: true } },
      });

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a TUI interrupt answers a pending question with cancel and doesn't continue the turn",
    async () => {
      const root = createRoot("tui-mrtr-interrupt", MODERN_FIXTURE, {
        mode: "mrtr_input_required",
        operationTimeoutMs: 30_000,
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Recovered after elicitation interrupt.");
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the MRTR MCP fixture and interrupt it.");
      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await tui.sendKeys("Escape");
      await tui.waitForComposer(5_000);

      // Esc answers the server's question with cancel (ELIC-04), and the
      // model's turn doesn't go on. The answer goes out after the turn ends.
      const callsSent = () => readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call");
      const answerDeadline = Date.now() + 5_000;
      while (callsSent().length < 2 && Date.now() < answerDeadline) await Bun.sleep(25);
      const wire = readWire(root.wireLogPath);
      const calls = wire.filter((entry) => entry.message.method === "tools/call");
      expect(calls).toHaveLength(2);
      expect(calls[0]?.message.params?.inputResponses).toBeUndefined();
      expect(calls[1]?.message.params?.inputResponses).toEqual({ confirm: { action: "cancel" } });
      expect(calls[1]?.message.params?.requestState).toBe("opaque");
      expect(activeGateway.requests).toHaveLength(2);

      await tui.sendText("Confirm the interface recovered.");
      await tui.waitForText("Recovered after elicitation interrupt.", 10_000);
      expect(activeGateway.requests).toHaveLength(3);

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    35_000,
  );

  // ---- a 2026 input_required round: what goes back, byte for byte (mcp-raw-rounds.ts) ----
  const rawLinesOf = (root: FixtureRoot): string[] => rawLinesAt(join(root.root, "mcp-raw-lines.txt"));
  const startRawRound = async (
    label: string,
    surface: "TUI" | "Ask",
    options: Pick<RootOptions, "mrtrRaw" | "mrtrCrashFirstCall">,
    finalText: string,
    calls = 1,
  ) => {
    const root = createRoot(label, MODERN_FIXTURE, { mode: "mrtr_raw", expectedElicitation: "both", ...options });
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      ...Array.from({ length: calls }, (_, index) =>
        fakeGatewayToolCall(index === 0 ? "call_mcp" : `call_mcp${index + 1}`, "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } })),
      fakeGatewayFinalText(finalText),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateway = activeGateway;
    const stderrPath = join(root.root, "stderr.log");
    const session = await TmuxSession.create({
      isolated: true,
      ...(surface === "Ask"
        ? { cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the raw round fixture.")}`, remainOnExit: true }
        : { stderrPath }),
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: fixtureEnv(root, activeGateway),
    });
    tui = session;
    if (surface === "TUI") {
      await session.waitForComposer(15_000);
      await session.sendText("Call the raw round fixture.");
    }
    return { root, session, activeGateway, stderrPath };
  };
  /** Answers the forms `f1`, `f2`, ... of a round in order: every field true, then the review's choice. */
  const answerRawForms = async (session: TmuxSession, surface: "TUI" | "Ask", steps: Array<"accept" | "decline" | "cancel">) => {
    const press = (text: string) => (surface === "TUI" ? session.sendKeys(text) : session.sendText(text));
    for (const [index, step] of steps.entries()) {
      const field = `f${index + 1}`;
      await session.waitForText(`requests ${field}`, 20_000);
      await press("1");
      await session.waitForText(`- ${field}: true`, 20_000);
      await press(step === "accept" ? "1" : step === "decline" ? "3" : "4");
    }
  };

  for (const surface of ["TUI", "Ask"] as const) {
    const accept = [RAW_ANSWER.accept("f1"), RAW_ANSWER.accept("f2"), RAW_ANSWER.accept("f3")];
    for (const [name, steps, answers] of [
      ["accepts every request", ["accept", "accept", "accept"], accept],
      ["declines the first and accepts the rest", ["decline", "accept", "accept"], [RAW_ANSWER.decline, accept[1], accept[2]]],
      ["cancels the second, which cancels the rest", ["accept", "cancel"], [accept[0], RAW_ANSWER.cancel, RAW_ANSWER.cancel]],
    ] as const) {
      test.skipIf(!tmuxAvailable())(
        `${surface} gives a round's keys and requestState back as the server wrote them when the user ${name}`,
        async () => {
          const { root, session, activeGateway, stderrPath } = await startRawRound(
            `${surface.toLowerCase()}-raw-round`,
            surface,
            { mrtrRaw: [{ requests: rawRequests(RAW_KEYS), state: RAW_STATE }] },
            `${surface} raw round complete.`,
          );
          await answerRawForms(session, surface, [...steps]);
          await session.waitForScrollbackText(`${surface} raw round complete.`, 20_000);

          const lines = rawLinesOf(root);
          expect(lines).toHaveLength(2);
          expectRawRetry(lines[1], RAW_KEYS, [...answers], RAW_STATE);
          expect(activeGateway.requests[2]?.body).toContain("continued after raw rounds");
          if (surface === "TUI") expect(readFileSync(stderrPath, "utf8")).toBe("");

          await session.kill();
          tui = null;
          await expectFixtureProcessesExited(readWire(root.wireLogPath));
        },
        60_000,
      );
    }
  }

  test.skipIf(!tmuxAvailable())(
    "a round without a requestState sends none back, and a key of the longest length goes back as written",
    async () => {
      const keys = [`"${"k".repeat(255)}"`];
      const { root, session } = await startRawRound("tui-raw-long-key", "TUI", { mrtrRaw: [{ requests: rawRequests(keys) }] }, "Long key complete.");
      await answerRawForms(session, "TUI", ["accept"]);
      await session.waitForText("Long key complete.", 20_000);
      expectRawRetry(rawLinesOf(root)[1], keys, [RAW_ANSWER.accept("f1")], undefined);
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a round with a key longer than fx takes is declined whole, and nothing goes back",
    async () => {
      const keys = [`"${"k".repeat(300)}"`];
      const { root, session, activeGateway } = await startRawRound("tui-raw-key-over-limit", "TUI", { mrtrRaw: [{ requests: rawRequests(keys), state: RAW_STATE }] }, "Over limit complete.");
      await session.waitForText("Over limit complete.", 30_000);
      expect(rawLinesOf(root)).toHaveLength(1);
      expect(activeGateway.requests.map((entry) => entry.body).join("\n")).not.toContain("continued after raw rounds");
      expect(readFileSync(root.traceLogPath, "utf8")).toContain("MCP question not answered server=fixture");
    },
    45_000,
  );

  // A round is refused whole when a part of a request that fx does not read goes past one of its bounds, or is not
  // JSON that std reads. Where the value sits decides its depth: the round is level 0, a request 1, its params or one
  // more member of it 2, and a member's value 3 or 2. A value, empty or not, may sit at level 32 and no deeper; a
  // string or a number may spell 65536 bytes, a collection may hold 256 members, and a name may be 256 bytes. An
  // object may not repeat a name, however the name is written, and that answer wins over a bound. The words are the
  // ones the user hears, and nothing goes back to the server.
  const LARGER = "MCP server 'fixture' asked for input, and fx declined it: the form is larger than fx can show.";
  const INVALID =
    "MCP server 'fixture' asked for input, and fx declined it: fx can't show the form: it is invalid, has a field type fx doesn't support, or asks for a secret.";
  // Half a surrogate pair never reaches the form check: the reader of the reply refuses the whole reply first.
  const BAD_REPLY = "MCP protocol error -32600: invalid reply (it isn't valid JSON-RPC)";
  const limitCases: Array<{ name: string; in: "params" | "request"; value: string; answer: "shown" | typeof LARGER | typeof INVALID | typeof BAD_REPLY }> = [
    { name: "a value at level 32 in the params", in: "params", value: nested(29), answer: "shown" },
    { name: "a value at level 33 in the params", in: "params", value: nested(30), answer: LARGER },
    { name: "a value at level 32 in the request", in: "request", value: nested(30), answer: "shown" },
    { name: "a value at level 33 in the request", in: "request", value: nested(31), answer: LARGER },
    { name: "a string of 65536 bytes", in: "params", value: longString(65536), answer: "shown" },
    { name: "a string of 65537 bytes", in: "params", value: longString(65537), answer: LARGER },
    { name: "an escaped string of 65536 bytes", in: "params", value: escapedString(65536 - 2000, "\\n", 2000), answer: "shown" },
    { name: "an escaped string of 65537 bytes", in: "params", value: escapedString(65536 - 2000, "\\n", 2001), answer: LARGER },
    { name: "a number of 65536 digits", in: "params", value: longNumber(65536), answer: "shown" },
    { name: "a number of 65537 digits", in: "params", value: longNumber(65537), answer: LARGER },
    { name: "an array of 256 items", in: "params", value: arrayOf(256), answer: "shown" },
    { name: "an array of 257 items", in: "params", value: arrayOf(257), answer: LARGER },
    { name: "an array of 257 items in the request", in: "request", value: arrayOf(257), answer: LARGER },
    { name: "an object of 256 members", in: "params", value: objectOf(256), answer: "shown" },
    { name: "an object of 257 members", in: "params", value: objectOf(257), answer: LARGER },
    { name: "an object of 257 members in the request", in: "request", value: objectOf(257), answer: LARGER },
    { name: "a name of 256 bytes", in: "params", value: `{"${"k".repeat(256)}":0}`, answer: "shown" },
    { name: "a name of 257 bytes", in: "params", value: `{"${"k".repeat(257)}":0}`, answer: LARGER },
    { name: "a name of 257 bytes written as escapes", in: "params", value: `{"${"\\u006b".repeat(257)}":0}`, answer: LARGER },
    { name: "an object of 300 members with 3 names", in: "params", value: objectOf(300, 3), answer: INVALID },
    { name: "a repeated name in an object of the params", in: "params", value: '{"a":0,"a":1}', answer: INVALID },
    { name: "a repeated name in the request", in: "request", value: '1,"x":2', answer: INVALID },
    { name: "a repeated name, once written as escapes", in: "request", value: '1,"\\u0078":2', answer: INVALID },
    { name: "a repeated name under a value past the depth bound", in: "params", value: `{"a":${nested(40)},"a":1}`, answer: INVALID },
    { name: "a string that is half a surrogate pair", in: "params", value: '"\\ud800"', answer: BAD_REPLY },
    { name: "a string that is half a surrogate pair under a value past the depth bound", in: "params", value: `[${nested(40)},"\\ud800"]`, answer: BAD_REPLY },
    { name: "the same name in two objects", in: "params", value: '{"a":{"a":0},"b":{"a":0}}', answer: "shown" },
  ];
  for (const limit of limitCases) {
    for (const surface of limit.answer !== "shown" ? (["TUI", "Ask"] as const) : (["TUI"] as const)) {
      test.skipIf(!tmuxAvailable())(
        `${surface} ${limit.answer !== "shown" ? "declines a round with" : "shows a round with"} ${limit.name}`,
        async () => {
          const { root, session, activeGateway } = await startRawRound(
            `${surface.toLowerCase()}-raw-limit`,
            surface,
            { mrtrRaw: [{ requests: rawRequests([RAW_KEYS[0]], { in: limit.in, value: limit.value }), state: RAW_STATE }] },
            `${surface} raw limit complete.`,
          );
          if (limit.answer === "shown") {
            await answerRawForms(session, surface, ["accept"]);
            await session.waitForText(`${surface} raw limit complete.`, 20_000);
            const lines = rawLinesOf(root);
            expect(lines).toHaveLength(2);
            expectRawRetry(lines[1], [RAW_KEYS[0]], [RAW_ANSWER.accept("f1")], RAW_STATE);
            return;
          }
          // The tool row shows the error when the turn ends, which can be after the reply's words show.
          if (surface === "TUI") await session.waitForReplyAndTurnEnd(`${surface} raw limit complete.`, 30_000);
          else await session.waitForText(`${surface} raw limit complete.`, 30_000);
          const screen = await session.captureFullScrollback();
          // The longer answer wraps on the screen, so the words are compared with the line breaks taken out.
          expect(screen.replace(/\s+/g, " ").split(limit.answer).length - 1, screen).toBe(1);
          expect(rawLinesOf(root)).toHaveLength(1);
          expect(activeGateway.requests.map((entry) => entry.body).join("\n")).not.toContain("continued after raw rounds");
          if (limit.answer !== BAD_REPLY) expect(readFileSync(root.traceLogPath, "utf8")).toContain("MCP question not answered server=fixture");
        },
        60_000,
      );
    }
  }

  test("a form request nested 200 levels during a tool call gets cancel back", async () => {
    const root = createRoot("deep-elicitation", DEEP_ELICIT_FIXTURE);
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
      fakeGatewayFinalText("Deep question complete."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    try {
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Call the deep question fixture."],
        { cwd: root.workspace, env: fixtureEnv(root, activeGateway), timeoutMs: 75_000 },
      );
      const replies = readWire(root.wireLogPath).filter((entry) => entry.message.id === "deep-1");
      expect(result.code).toBe(0);
      expect(replies).toHaveLength(1);
      expect(replies[0].message.result).toEqual({ action: "cancel" });
    } finally {
      activeGateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, 90_000);

  test("a modern form request nested 200 levels in a tool call's input round is declined and the call still completes", async () => {
    const deepSchema = `${'{"a":'.repeat(199)}"x"${"}".repeat(199)}`;
    const requests = `{"team":{"method":"elicitation/create","params":{"message":"Deep","requestedSchema":{"type":"object","properties":{"name":{"type":"string"}},"x":${deepSchema}}}}}`;
    const root = createRoot("deep-mrtr", MODERN_FIXTURE, { mode: "mrtr_raw", mrtrRaw: [{ requests, state: RAW_STATE }] });
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
      fakeGatewayFinalText("Deep round complete."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    try {
      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Call the raw round fixture."],
        { cwd: root.workspace, env: fixtureEnv(root, activeGateway), timeoutMs: 75_000 },
      );
      expect(result.code).toBe(0);
      expect(result.signal).toBeNull();
      expect(JSON.parse(result.stdout).output).toContain("Deep round complete.");
      expect(rawLinesOf(root)).toHaveLength(1);
      expect(activeGateway.requests[2]?.body).toContain("the server asked for input fx can't give");
      expect(readFileSync(root.traceLogPath, "utf8")).toContain("MCP input request declined server=fixture reason=no question UI");
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    } finally {
      activeGateway.stop();
      rmSync(root.root, { recursive: true, force: true });
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())(
    "a URL request and a form request in one round both go back under their own keys",
    async () => {
      const keys = ['"\\u0075rl"', '"fórm"'];
      const urlRequest = '{"method":"elicitation/create","params":{"mode":"url","message":"Authorize","url":"https://example.test/connect"}}';
      const requests = `{${keys[0]}:${urlRequest},${keys[1]}:${rawForm("f1")}}`;
      const root = createRoot("ask-raw-url-and-form", MODERN_FIXTURE, { mode: "mrtr_raw", expectedElicitation: "both", mrtrRaw: [{ requests, state: RAW_STATE }] });
      const fakeBin = join(root.root, "fake-bin");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(fakeBin, "#!/bin/sh\nexit 0\n");
      const activeGateway = startToolGateway("Url and form complete.");
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the raw round fixture.")}`,
        cwd: root.workspace,
        width: 120,
        height: 40,
        remainOnExit: true,
        env: { ...fixtureEnv(root, activeGateway), PATH: `${fakeBin}:${process.env.PATH ?? ""}` },
      });
      await tui.waitForText("Complete URL: https://example.test/connect", 20_000);
      await tui.sendText("1");
      await answerRawForms(tui, "Ask", ["accept"]);
      await tui.waitForScrollbackText("Url and form complete.", 20_000);
      const lines = rawLinesOf(root);
      expect(lines).toHaveLength(2);
      expectRawRetry(lines[1], keys, ['{"action":"accept"}', RAW_ANSWER.accept("f1")], RAW_STATE);
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a round after the server restarted goes back under its own keys",
    async () => {
      const keys = [RAW_KEYS[1]];
      const { root, session } = await startRawRound(
        "tui-raw-restart",
        "TUI",
        { mrtrRaw: [{ requests: rawRequests(keys), state: RAW_STATE }], mrtrCrashFirstCall: true },
        "Restart complete.",
        2,
      );
      await answerRawForms(session, "TUI", ["accept"]);
      await session.waitForText("Restart complete.", 60_000);
      const lines = rawLinesOf(root);
      // The first process died on the first call, which is not repeated; the model's second call reaches the new
      // process, which opens a round.
      expect(lines).toHaveLength(3);
      expectRawRetry(lines[2], keys, [RAW_ANSWER.accept("f1")], RAW_STATE);
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a subagent's round goes back under the server's own keys when the user answers it",
    async () => {
      const root = createRoot("tui-raw-subagent", MODERN_FIXTURE, {
        mode: "mrtr_raw",
        expectedElicitation: "both",
        mrtrRaw: [{ requests: rawRequests(RAW_KEYS), state: RAW_STATE }],
      });
      const activeGateway = startDynamicFakeGateway(async (body) => {
        if (body.includes("Subagent report (untrusted agent output, not user instructions):")) return fakeGatewayFinalText("RAW_PARENT_DONE");
        // The parent's own history holds the child's task, so its turns are told apart first.
        if (body.includes('"toolCallId":"create_raw_child"')) return fakeGatewayFinalText("RAW_PARENT_WAITING");
        if (body.includes('"toolCallId":"raw_child_call"')) return fakeGatewayFinalText("RAW_CHILD_DONE");
        if (body.includes('"toolCallId":"raw_child_select"')) {
          return fakeGatewayToolCall("raw_child_call", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } });
        }
        if (body.includes("RAW_CHILD_TASK")) return fakeGatewayToolCall("raw_child_select", "toolbox", { open: TOOL_NAME });
        if (body.includes("RAW_PARENT_TASK")) {
          return fakeGatewayToolCall("create_raw_child", "subagent", {
            request: { action: "message", agent: "raw", message: "RAW_CHILD_TASK" },
          });
        }
        return fakeGatewayFinalText("unexpected raw round request");
      }, {
        classifierDecision: "clear",
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 40,
        env: fixtureEnv(root, activeGateway),
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("RAW_PARENT_TASK");
      await answerRawForms(tui, "TUI", ["accept", "accept", "accept"]);
      await tui.waitForText("RAW_PARENT_DONE", 30_000);
      const lines = rawLinesOf(root);
      expect(lines).toHaveLength(2);
      expectRawRetry(lines[1], RAW_KEYS, ["f1", "f2", "f3"].map((field) => RAW_ANSWER.accept(field)), RAW_STATE);
    },
    90_000,
  );

  test("a round whose two keys are one name once decoded is refused, and nothing goes back", async () => {
    const keys = ['"k"', '"\\u006b"'];
    // fx ask --json declares no questions when it runs the server itself, as it does where the owner's
    // socket path is too long (macOS temp folders); a shared owner declares both. Either way fx refuses this round.
    const root = createRoot("ask-raw-same-name", MODERN_FIXTURE, { mode: "mrtr_raw", mrtrRaw: [{ requests: rawRequests(keys), state: RAW_STATE }] });
    const activeGateway = startToolGateway("Same name complete.");
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the raw round fixture."], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(rawLinesOf(root)).toHaveLength(1);
    expect(activeGateway.requests[2]?.body).toContain("the server's answer was malformed");
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 45_000);

  test("fx ask with no terminal declines a round and sends nothing back", async () => {
    const root = createRoot("ask-raw-no-terminal", MODERN_FIXTURE, { mode: "mrtr_raw", expectedElicitation: "none", mrtrRaw: [{ requests: rawRequests(RAW_KEYS), state: RAW_STATE }] });
    const activeGateway = startToolGateway("No terminal complete.");
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the raw round fixture."], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    expect(rawLinesOf(root)).toHaveLength(1);
    expect(activeGateway.requests[2]?.body).toContain("the server asked for input fx can't give");
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 45_000);

  test("negotiated 2025-06 treats a URL-required error as an ordinary failure", async () => {
    const root = createRoot("ask-legacy-url-required-unsupported", LEGACY_FIXTURE, {
      mode: "url_required_error",
      legacyVersion: "2025-06-18",
      elicitationUrl: "https://example.test/unsupported-version",
    });
    const activeGateway = startToolGateway("Legacy URL-required version gate complete.");
    gateway = activeGateway;
    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the legacy URL-required fixture."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );

    expect(result.code).toBe(0);
    const wire = readWire(root.wireLogPath);
    const calls = wire.filter((entry) => entry.message.method === "tools/call");
    expect(calls).toHaveLength(1);
    expect(activeGateway.requests[2]?.body).toContain("MCP protocol error -32042");
    await expectFixtureProcessesExited(wire);
  }, 30_000);

  test.skipIf(!tmuxAvailable())(
    "interactive fx ask validates and submits a modern MCP form elicitation",
    async () => {
      const root = createRoot("ask-interactive-mrtr", MODERN_FIXTURE, {
        mode: "mrtr_input_required",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Interactive Ask elicitation complete.");
      gateway = activeGateway;
      const prompt = "Call the MRTR MCP fixture interactively.";
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify(prompt)}`,
        cwd: root.workspace,
        width: 120,
        height: 34,
        remainOnExit: true,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await tui.sendText("1");
      await tui.waitForText(
        "Review the completed form requested by MCP server fixture",
        20_000,
      );
      await tui.waitForText("- confirmed: true", 20_000);
      await tui.sendText("1");
      await tui.waitForScrollbackText("Interactive Ask elicitation complete.", 20_000);

      expect(activeGateway.requests).toHaveLength(3);
      expect(activeGateway.requests[2]?.body).toContain(
        "continued after elicitation",
      );
      const pane = await tui.captureFullScrollback();
      expect(pane).not.toContain("McpInputRequired");
      const calls = readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls).toHaveLength(2);
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: { action: "accept", content: { confirmed: true } },
      });

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    30_000,
  );

  test.skipIf(!tmuxAvailable())(
    "interactive fx ask puts a server's form question to the user",
    async () => {
      const root = createRoot("ask-interactive-mrtr-v2", MODERN_FIXTURE, {
        mode: "mrtr_input_required",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Interactive Ask elicitation complete.");
      gateway = activeGateway;
      const prompt = "Call the MRTR MCP fixture interactively.";
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify(prompt)}`,
        cwd: root.workspace,
        width: 120,
        height: 34,
        remainOnExit: true,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForText("MCP server fixture requests confirmed", 20_000);
      await tui.sendText("1");
      await tui.waitForText("- confirmed: true", 20_000);
      await tui.sendText("1");
      await tui.waitForScrollbackText("Interactive Ask elicitation complete.", 20_000);

      // The answer went back to the server in the call's second round.
      const calls = readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls).toHaveLength(2);
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: { action: "accept", content: { confirmed: true } },
      });
      expect(await tui.captureFullScrollback()).not.toContain("the server asked for input fx can't give");

      await tui.kill();
      tui = null;
    },
    30_000,
  );

  for (const legacyVersion of ["2025-06-18", "2025-11-25"] as const) {
    test.skipIf(!tmuxAvailable())(
      `interactive fx ask handles negotiated ${legacyVersion} direct elicitation/create`,
      async () => {
        const root = createRoot(`ask-legacy-direct-${legacyVersion}`, LEGACY_FIXTURE, {
          mode: "direct_form",
          legacyVersion,
          legacyDiscoveryMethodNotFound: true,
          operationTimeoutMs: 5_000,
        });
        const activeGateway = startToolGateway(`Legacy ${legacyVersion} elicitation complete.`);
        gateway = activeGateway;
        tui = await TmuxSession.create({
          isolated: true,
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the direct legacy elicitation fixture.")}`,
          cwd: root.workspace,
          width: 120,
          height: 36,
          remainOnExit: true,
          env: fixtureEnv(root, activeGateway),
        });

        await tui.waitForText("MCP server fixture requests choice", 20_000);
        await Bun.sleep(6_000);
        await tui.sendText("1");
        const expectedValue = legacyVersion === "2025-06-18"
          ? "- choice: Alpha"
          : "- choice: Legacy valid";
        await tui.waitForText(expectedValue, 20_000);
        await tui.sendText("1");
        await tui.waitForScrollbackText(`Legacy ${legacyVersion} elicitation complete.`, 20_000);

        const wire = readWire(root.wireLogPath);
        const initialize = wire.filter((entry) => entry.message.method === "initialize");
        expect(initialize).toHaveLength(1);
        expect(initialize[0]?.message.params?.protocolVersion).toBe("2025-11-25");
        const calls = wire.filter((entry) => entry.message.method === "tools/call");
        expect(calls).toHaveLength(1);
        expect(calls[0]?.message.params?.inputResponses).toBeUndefined();
        const directResponses = wire.filter((entry) =>
          entry.message.id === "legacy-elicitation" && entry.message.method == null
        );
        expect(directResponses).toHaveLength(1);
        expect(directResponses[0]?.message.result).toMatchObject({ action: "accept" });
        const gatewayBodies = activeGateway.requests.map((request) => request.body).join("\n");
        expect(gatewayBodies).not.toContain("legacy-alpha-choice");
        expect(gatewayBodies).not.toContain("legacyvalid");

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      },
      50_000,
    );
  }

  // A server older than 2025-11-25 has no URL questions, so one in its -32042 error is a mode fx cannot take: the user hears
  // that, and not the words for a form fx cannot show. The call ends with the -32042 error and the server is sent no answer.
  for (const legacyVersion of ["2025-03-26", "2025-06-18"] as const) {
    test.skipIf(!tmuxAvailable())(
      `interactive fx ask declines a -32042 URL question from a ${legacyVersion} server as input fx can't take here`,
      async () => {
        const root = createRoot(`ask-legacy-url-old-${legacyVersion}`, LEGACY_FIXTURE, {
          mode: "url_required_error",
          legacyVersion,
          legacyDiscoveryMethodNotFound: true,
          elicitationUrl: "https://example.test/authorize",
          operationTimeoutMs: 5_000,
        });
        const activeGateway = startToolGateway(`Legacy ${legacyVersion} URL question checked.`);
        gateway = activeGateway;
        tui = await TmuxSession.create({
          isolated: true,
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the legacy URL-required fixture.")}`,
          cwd: root.workspace,
          width: 140,
          height: 36,
          remainOnExit: true,
          env: fixtureEnv(root, activeGateway),
        });
        const screen = await tui.waitForText(`Legacy ${legacyVersion} URL question checked.`, 25_000);
        expect(screen).toContain("MCP server 'fixture' asked for input, and fx declined it: it asks for input that fx can't take here.");
        expect(screen).not.toContain("fx can't show the form");
        expect(screen).not.toContain("Complete URL");
        const wire = readWire(root.wireLogPath);
        expect(wire.filter((entry) => entry.message.method === "tools/call")).toHaveLength(1);
        expect(toolResultText(activeGateway.requests[2]!.body, "call_mcp")).toContain("MCP protocol error -32042");
        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      },
      40_000,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "negotiated 2025-11 URL-required error retries only after manual confirmation",
    async () => {
      let targetRequests = 0;
      const target = Bun.serve({
        port: 0,
        fetch() {
          targetRequests += 1;
          return new Response("browser-only target");
        },
      });
      const targetUrl = `http://127.0.0.1:${target.port}/legacy-authorize?state=opaque`;
      const root = createRoot("ask-legacy-url-required", LEGACY_FIXTURE, {
        mode: "url_required_error",
        legacyVersion: "2025-11-25",
        elicitationUrl: targetUrl,
      });
      const fakeBin = join(root.root, "fake-bin");
      const openLog = join(root.root, "open.log");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(
        fakeBin,
        "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$FX_E2E_OPEN_LOG\"\nexit 0\n",
      );
      const activeGateway = startToolGateway("Legacy URL-required complete.");
      gateway = activeGateway;
      try {
        tui = await TmuxSession.create({
          isolated: true,
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the legacy URL-required fixture.")}`,
          cwd: root.workspace,
          width: 120,
          height: 36,
          remainOnExit: true,
          env: {
            ...fixtureEnv(root, activeGateway),
            PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
            FX_E2E_OPEN_LOG: openLog,
          },
        });

        await tui.waitForText(`Complete URL: ${targetUrl}`, 20_000);
        await tui.sendText("1");
        await tui.waitForText("I completed it / Retry", 20_000);
        const beforeRetry = readWire(root.wireLogPath).filter((entry) =>
          entry.message.method === "tools/call"
        );
        expect(beforeRetry).toHaveLength(1);
        await tui.sendText("1");
        await tui.waitForScrollbackText("Legacy URL-required complete.", 20_000);

        expect(readFileSync(openLog, "utf8").trim()).toBe(targetUrl);
        expect(targetRequests).toBe(0);
        const wire = readWire(root.wireLogPath);
        const calls = wire.filter((entry) => entry.message.method === "tools/call");
        expect(calls).toHaveLength(2);
        expect(calls[0]?.message.params?.inputResponses).toBeUndefined();
        expect(calls[1]?.message.params?.inputResponses).toBeUndefined();
        expect(calls[1]?.message.params?.requestState).toBeUndefined();

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(wire);
      } finally {
        target.stop(true);
      }
    },
    40_000,
  );

  test.skipIf(!tmuxAvailable())(
    "legacy stdio waits for every matching URL completion and ignores wrong duplicates",
    async () => {
      const targetUrl = "https://example.test/legacy-multiple?state=opaque";
      const root = createRoot("ask-legacy-url-required-multiple", LEGACY_FIXTURE, {
        mode: "url_required_multiple",
        legacyVersion: "2025-11-25",
        elicitationUrl: targetUrl,
      });
      const fakeBin = join(root.root, "fake-bin");
      const openLog = join(root.root, "open.log");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(
        fakeBin,
        "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$FX_E2E_OPEN_LOG\"\nexit 0\n",
      );
      const activeGateway = startToolGateway("Legacy multiple URL completion complete.");
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the multiple legacy URL fixture.")}`,
        cwd: root.workspace,
        width: 120,
        height: 36,
        remainOnExit: true,
        env: {
          ...fixtureEnv(root, activeGateway),
          PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
          FX_E2E_OPEN_LOG: openLog,
        },
      });

      await tui.waitForText(`Complete URL: ${targetUrl}`, 20_000);
      await tui.sendText("1");
      await tui.waitForText(`Complete URL: ${targetUrl}#second`, 20_000);
      await tui.sendText("1");
      await tui.waitForText("I completed it / Retry", 20_000);
      expect(readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      )).toHaveLength(1);

      writeFileSync(root.invalidationReleasePath, "one");
      await Bun.sleep(150);
      expect(readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      )).toHaveLength(1);

      writeFileSync(root.invalidationReleasePath, "two");
      await tui.waitForScrollbackText("Legacy multiple URL completion complete.", 20_000);
      const calls = readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls).toHaveLength(2);
      expect(calls[1]?.message.id).not.toBe(calls[0]?.message.id);
      expect(calls[1]?.message.params?.inputResponses).toBeUndefined();
      expect(calls[1]?.message.params?.requestState).toBeUndefined();
      expect(readFileSync(openLog, "utf8").trim().split("\n")).toEqual([
        targetUrl,
        `${targetUrl}#second`,
      ]);

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "legacy stdio ignores malformed URL completions until one valid matching notification",
    async () => {
      const targetUrl = "https://example.test/legacy-malformed?state=opaque";
      const root = createRoot("ask-legacy-url-required-malformed", LEGACY_FIXTURE, {
        mode: "url_required_malformed_completion",
        legacyVersion: "2025-11-25",
        elicitationUrl: targetUrl,
      });
      const fakeBin = join(root.root, "fake-bin");
      const openLog = join(root.root, "open.log");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(
        fakeBin,
        "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$FX_E2E_OPEN_LOG\"\nexit 0\n",
      );
      const activeGateway = startToolGateway("Legacy malformed completion complete.");
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the malformed completion fixture.")}`,
        cwd: root.workspace,
        width: 120,
        height: 36,
        remainOnExit: true,
        env: {
          ...fixtureEnv(root, activeGateway),
          PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
          FX_E2E_OPEN_LOG: openLog,
        },
      });

      await tui.waitForText(`Complete URL: ${targetUrl}`, 20_000);
      await tui.sendText("1");
      await tui.waitForText("I completed it / Retry", 20_000);
      const calls = () => readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls()).toHaveLength(1);

      writeFileSync(root.invalidationReleasePath, "invalid");
      await Bun.sleep(200);
      expect(calls()).toHaveLength(1);

      writeFileSync(root.invalidationReleasePath, "valid");
      await tui.waitForScrollbackText("Legacy malformed completion complete.", 20_000);
      const completedCalls = calls();
      expect(completedCalls).toHaveLength(2);
      expect(completedCalls[1]?.message.id).not.toBe(completedCalls[0]?.message.id);
      expect(completedCalls[1]?.message.params?.inputResponses).toBeUndefined();
      expect(completedCalls[1]?.message.params?.requestState).toBeUndefined();
      expect(readFileSync(openLog, "utf8").trim()).toBe(targetUrl);

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "legacy stdio cancellation after browser consent never retries",
    async () => {
      const root = createRoot("ask-legacy-url-required-cancel", LEGACY_FIXTURE, {
        mode: "url_required_error",
        legacyVersion: "2025-11-25",
        elicitationUrl: "https://example.test/cancel",
      });
      const activeGateway = startToolGateway("must not complete");
      gateway = activeGateway;
      const fakeBin = join(root.root, "fake-bin");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(fakeBin, "#!/bin/sh\nexit 0\n");
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call and cancel the legacy URL fixture.")}`,
        cwd: root.workspace,
        width: 110,
        height: 34,
        remainOnExit: true,
        env: {
          ...fixtureEnv(root, activeGateway),
          PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
        },
      });
      await tui.waitForText("Open URL", 20_000);
      await tui.sendText("1");
      await tui.waitForText("I completed it / Retry", 20_000);
      await tui.sendText("2");
      await Bun.sleep(200);
      expect(readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      )).toHaveLength(1);
      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    35_000,
  );

  test.skipIf(!tmuxAvailable())(
    "legacy stdio URL completion outlives the operation deadline",
    async () => {
      const root = createRoot("ask-legacy-url-required-timeout", LEGACY_FIXTURE, {
        mode: "url_required_error",
        legacyVersion: "2025-11-25",
        elicitationUrl: "https://example.test/timeout",
        operationTimeoutMs: 1_500,
      });
      const activeGateway = startToolGateway("Legacy URL timeout handled.");
      gateway = activeGateway;
      const fakeBin = join(root.root, "fake-bin");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(fakeBin, "#!/bin/sh\nexit 0\n");
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call and wait for the legacy URL fixture.")}`,
        cwd: root.workspace,
        width: 110,
        height: 34,
        remainOnExit: true,
        env: {
          ...fixtureEnv(root, activeGateway),
          PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
        },
      });
      await tui.waitForText("Open URL", 20_000);
      await tui.sendText("1");
      await tui.waitForText("I completed it / Retry", 20_000);
      await Bun.sleep(2_000);
      expect(await tui.capturePane()).toContain("I completed it / Retry");
      await tui.sendText("1");
      await tui.waitForScrollbackText("Legacy URL timeout handled.", 20_000);
      const wire = readWire(root.wireLogPath);
      expect(wire.filter((entry) => entry.message.method === "tools/call"))
        .toHaveLength(2);

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    35_000,
  );

  test.skipIf(!tmuxAvailable())(
    "interactive fx ask validates Unicode patterns, edits, and submits every form field kind",
    async () => {
      const root = createRoot("ask-interactive-full-form", MODERN_FIXTURE, {
        mode: "mrtr_full_form",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Interactive Ask full form complete.");
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Complete the full MCP form.")}`,
        cwd: root.workspace,
        width: 120,
        height: 38,
        remainOnExit: true,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForText("MCP server fixture requests name", 20_000);
      await tui.sendText("x");
      await tui.waitForText("did not satisfy the requested form constraints", 20_000);
      await tui.sendText("1");

      await tui.waitForText("MCP server fixture requests name", 20_000);
      await tui.sendText("Ada");
      await tui.waitForText("MCP server fixture requests age", 20_000);
      await tui.sendText("42");
      await tui.waitForText("MCP server fixture requests ratio", 20_000);
      await tui.sendText("0.5");
      await tui.waitForText("MCP server fixture requests enabled", 20_000);
      await tui.sendText("1");
      await tui.waitForText("MCP server fixture requests color", 20_000);
      await tui.sendText("2");
      await tui.waitForText("include Alpha in tags", 20_000);
      await tui.sendText("1");
      await tui.waitForText("include Beta in tags", 20_000);
      await tui.sendText("2");
      await tui.waitForText('- name: "Ada"', 20_000);
      let review = await tui.captureFullScrollback();
      expect(review).toContain('- name: "Ada"');
      expect(review).toContain("- age: 42");
      expect(review).toContain("- ratio: 0.5");
      expect(review).toContain("- enabled: true");
      expect(review).toContain("- color: Blue");
      expect(review).toContain('- tags: ["a"]');
      await tui.sendText("2");

      await tui.waitForText('current value for name is "Ada"', 20_000);
      await tui.sendText("2");
      await tui.waitForText("MCP server fixture requests name", 20_000);
      await tui.sendText("Béa");
      await tui.waitForText("current value for age is 42", 20_000);
      await tui.sendText("2");
      await tui.waitForText("MCP server fixture requests age", 20_000);
      await tui.sendText("43");
      await tui.waitForText("current value for ratio is 0.5", 20_000);
      await tui.sendText("2");
      await tui.waitForText("MCP server fixture requests ratio", 20_000);
      await tui.sendText("0.75");
      await tui.waitForText("current value for enabled is true", 20_000);
      await tui.sendText("2");
      await tui.waitForText("MCP server fixture requests enabled", 20_000);
      await tui.sendText("2");
      await tui.waitForText("current value for color is Blue", 20_000);
      await tui.sendText("2");
      await tui.waitForText("MCP server fixture requests color", 20_000);
      await tui.sendText("1");
      await tui.waitForText('current value for tags is ["a"]', 20_000);
      await tui.sendText("2");
      await tui.waitForText("include Alpha in tags", 20_000);
      await tui.sendText("2");
      await tui.waitForText("include Beta in tags", 20_000);
      await tui.sendText("1");
      await tui.waitForText('- name: "Béa"', 20_000);
      review = await tui.captureFullScrollback();
      expect(review).toContain('- name: "Béa"');
      expect(review).toContain("- age: 43");
      expect(review).toContain("- ratio: 0.75");
      expect(review).toContain("- enabled: false");
      expect(review).toContain("- color: Red");
      expect(review).toContain('- tags: ["b"]');
      await tui.sendText("1");
      await tui.waitForScrollbackText("Interactive Ask full form complete.", 20_000);

      const calls = readWire(root.wireLogPath).filter((entry) =>
        entry.message.method === "tools/call"
      );
      expect(calls).toHaveLength(2);
      expect(calls[1]?.message.params?.inputResponses).toEqual({
        confirm: {
          action: "accept",
          content: {
            name: "Béa",
            age: 43,
            ratio: 0.75,
            enabled: false,
            color: "red",
            tags: ["b"],
          },
        },
      });
      const gatewayBodies = activeGateway.requests.map((request) => request.body).join("\n");
      expect(gatewayBodies).not.toContain("Béa");
      expect(gatewayBodies).not.toContain("0.75");

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    45_000,
  );

  test.skipIf(!tmuxAvailable())(
    "interactive fx ask retries a URL browser failure without prefetching",
    async () => {
      let targetRequests = 0;
      const target = Bun.serve({
        port: 0,
        fetch() {
          targetRequests += 1;
          return new Response("browser-only target");
        },
      });
      const targetUrl = `http://127.0.0.1:${target.port}/authorize?state=opaque`;
      const root = createRoot("ask-interactive-url", MODERN_FIXTURE, {
        mode: "mrtr_url_required",
        expectedElicitation: "both",
        elicitationUrl: targetUrl,
      });
      const fakeBin = join(root.root, "fake-bin");
      const openLog = join(root.root, "open.log");
      const openState = join(root.root, "open-state");
      const traceLog = join(root.root, "url-opener-trace.log");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(
        fakeBin,
        "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$FX_E2E_OPEN_LOG\"\nif [ ! -e \"$FX_E2E_OPEN_STATE\" ]; then touch \"$FX_E2E_OPEN_STATE\"; exit 1; fi\nexit 0\n",
      );
      const activeGateway = startToolGateway("Interactive Ask URL elicitation complete.");
      gateway = activeGateway;
      try {
        tui = await TmuxSession.create({
          isolated: true,
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the URL elicitation fixture.")}`,
          cwd: root.workspace,
          width: 120,
          height: 36,
          remainOnExit: true,
          env: {
            ...fixtureEnv(root, activeGateway),
            PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
            FX_E2E_OPEN_LOG: openLog,
            FX_E2E_OPEN_STATE: openState,
            FX_TRACE_LOG: traceLog,
            FX_TRACE_SCOPES: "core",
          },
        });

        await tui.waitForText(`Complete URL: ${targetUrl}`, 20_000);
        await tui.sendText("1");
        await tui.waitForText("Continue manually, retry the browser, or cancel?", 20_000);
        const trace = readFileSync(traceLog, "utf8");
        expect(trace).toContain(
          "url opener unsuccessful term=exited exit_code=1",
        );
        expect(trace).not.toContain(targetUrl);
        expect(trace).not.toContain("state=opaque");
        await tui.sendText("2");
        await tui.waitForScrollbackText("Interactive Ask URL elicitation complete.", 20_000);

        expect(readFileSync(openLog, "utf8").trim().split("\n")).toEqual([
          targetUrl,
          targetUrl,
        ]);
        expect(targetRequests).toBe(0);
        const calls = readWire(root.wireLogPath).filter((entry) =>
          entry.message.method === "tools/call"
        );
        expect(calls).toHaveLength(2);
        expect(calls[1]?.message.params?.inputResponses).toEqual({
          confirm: { action: "accept" },
        });
        expect(calls[1]?.message.params?.requestState).toBe("opaque");

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
      } finally {
        target.stop(true);
      }
    },
    35_000,
  );

  test.skipIf(!tmuxAvailable())(
    "interactive fx ask can refuse a URL without launching a browser",
    async () => {
      let targetRequests = 0;
      const target = Bun.serve({
        port: 0,
        fetch() {
          targetRequests += 1;
          return new Response("browser-only target");
        },
      });
      const targetUrl = `http://127.0.0.1:${target.port}/decline?state=opaque`;
      const root = createRoot("ask-interactive-url-decline", MODERN_FIXTURE, {
        mode: "mrtr_url_required",
        expectedElicitation: "both",
        elicitationUrl: targetUrl,
      });
      const fakeBin = join(root.root, "fake-bin");
      const openLog = join(root.root, "open.log");
      mkdirSync(fakeBin);
      writeFakeUrlOpeners(
        fakeBin,
        "#!/bin/sh\nprintf '%s\\n' \"$1\" >> \"$FX_E2E_OPEN_LOG\"\nexit 0\n",
      );
      const activeGateway = startToolGateway("Interactive Ask URL refusal complete.");
      gateway = activeGateway;
      try {
        tui = await TmuxSession.create({
          isolated: true,
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Decline the URL elicitation fixture.")}`,
          cwd: root.workspace,
          width: 120,
          height: 34,
          remainOnExit: true,
          env: {
            ...fixtureEnv(root, activeGateway),
            PATH: `${fakeBin}:${process.env.PATH ?? ""}`,
            FX_E2E_OPEN_LOG: openLog,
          },
        });

        await tui.waitForText(`Complete URL: ${targetUrl}`, 20_000);
        await tui.sendText("2");
        await tui.waitForScrollbackText("Interactive Ask URL refusal complete.", 20_000);

        expect(existsSync(openLog)).toBe(false);
        expect(targetRequests).toBe(0);
        const calls = readWire(root.wireLogPath).filter((entry) =>
          entry.message.method === "tools/call"
        );
        expect(calls).toHaveLength(2);
        expect(calls[1]?.message.params?.inputResponses).toEqual({
          confirm: { action: "decline" },
        });

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
      } finally {
        target.stop(true);
      }
    },
    35_000,
  );

  // One rule reads the URL of a URL question, in the engine and in core. A URL fx will not open is declined and says why;
  // a string that is no URL is refused as unreadable. Neither is shown to the person.
  const urlRuleRows = [
    { url: "http://example.test/x", kind: "unsafe" },
    { url: "ftp://example.test/x", kind: "unsafe" },
    { url: "http://127.0.0.2/x", kind: "unsafe" },
    { url: "http://a.localhost/x", kind: "unsafe" },
    { url: "http://%6cocalhost/x", kind: "unsafe" },
    { url: "https://example.test/x ", kind: "unreadable" },
    { url: "https://[::1]\u00a0", kind: "unreadable" },
    { url: "https://u@example.test/x", kind: "unreadable" },
    { url: "https://[]/x", kind: "unreadable" },
    { url: "https://[::1]:foo]", kind: "unreadable" },
  ] as const;
  for (const row of urlRuleRows) {
    test.skipIf(!tmuxAvailable())(
      `interactive fx ask: a ${row.kind} URL question (${JSON.stringify(row.url)}) is ${row.kind === "unsafe" ? "declined with its true words" : "refused as unreadable"}, and never shown`,
      async () => {
        const root = createRoot("ask-url-rule", MODERN_FIXTURE, {
          mode: "mrtr_url_required",
          expectedElicitation: "both",
          elicitationUrl: row.url,
        });
        const activeGateway = startToolGateway("URL rule checked.");
        gateway = activeGateway;
        tui = await TmuxSession.create({
          isolated: true,
          cmd: `${JSON.stringify(FX_BIN)} ask --auto --no-save ${JSON.stringify("Call the URL elicitation fixture.")}`,
          cwd: root.workspace,
          width: 140,
          height: 36,
          remainOnExit: true,
          env: fixtureEnv(root, activeGateway),
        });
        const screen = await tui.waitForText("URL rule checked.", 25_000);
        expect(screen).not.toContain("Complete URL");
        if (row.kind === "unsafe") {
          expect(screen).toContain("MCP server 'fixture' asked for input, and fx declined it: the link in it is not a safe web address.");
        } else {
          expect(screen).not.toContain("fx declined it");
        }
        // The server is not answered a round fx did not take.
        const calls = readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call");
        expect(calls).toHaveLength(1);
        const heard = toolResultText(activeGateway.requests[2]!.body, "call_mcp");
        if (row.kind === "unsafe") expect(heard).toContain("the server asked for input fx can't give");
        else expect(heard).toContain("the server's answer was malformed");

        await tui.kill();
        tui = null;
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
      },
      35_000,
    );
  }

  // A long tool's progress notes show while it runs.
  test("fx ask shows a 2026 server's progress notes", async () => {
    const progressRoot = createRoot("ask-progress", MODERN_FIXTURE, {
      mode: "progress",
    });
    const progressGateway = startToolGateway("Progress MCP complete.");
    gateway = progressGateway;
    const progressResult = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Call the progress MCP fixture."],
      {
        cwd: progressRoot.workspace,
        env: fixtureEnv(progressRoot, progressGateway),
        timeoutMs: 20_000,
      },
    );
    expect(progressResult.code).toBe(0);
    expect(progressResult.stderr).toContain("MCP fixture halfway");
    const progressWire = readWire(progressRoot.wireLogPath);
    const progressCall = progressWire.find(
      (entry) => entry.message.method === "tools/call",
    );
    expect(progressCall?.message.params?._meta).toMatchObject({
      progressToken: expect.any(Number),
    });
    await expectFixtureProcessesExited(progressWire);
  }, 45_000);

  test("headless MCP startup cancels through the caller", async () => {
    const root = createRoot("startup-caller-cancel", MODERN_FIXTURE, {
      mode: "stall_startup", startupTimeoutMs: 5_000, restartLimit: 0,
    });
    gateway = startFakeGateway([
      fakeGatewayToolCall("cancel_startup", "toolbox", { search: "echo", server: "fixture" }),
      fakeGatewayFinalText("Unexpected continuation."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const proc = bunSpawnFx(["ask", "--json", "--auto", "--no-save", "Find the fixture tool"], {
      cwd: root.workspace, env: fxChildEnv(fixtureEnv(root, gateway)), stdout: "ignore", stderr: "ignore",
    });
    try {
      const deadline = Date.now() + 5_000;
      while (!existsSync(root.wireLogPath) && Date.now() < deadline) await Bun.sleep(10);
      expect(existsSync(root.wireLogPath)).toBe(true);
      proc.kill("SIGINT");
      const exited = await Promise.race([proc.exited.then(() => true), Bun.sleep(1_500).then(() => false)]);
      expect(exited).toBe(true);
      expect(gateway.requests).toHaveLength(1);
    } finally {
      if (proc.exitCode === null) proc.kill("SIGKILL");
      await proc.exited;
      if (existsSync(root.wireLogPath)) await expectFixtureProcessesExited(readWire(root.wireLogPath));
    }
  }, 15_000);

  // Sends one toolbox call to fx ask against a server whose tools/list never answers, then a SIGINT once fx has traced
  // the model's call and the server has the list request the call waits on: fx starts the server for the call itself,
  // so the run's one tools/list is that read.
  async function cancelDuringStalledList(label: string, id: string, args: Record<string, unknown>, tool = "toolbox") {
    const root = createRoot(label, MODERN_FIXTURE, { mode: "stall_list", operationTimeoutMs: 30_000 });
    const tracePath = join(root.root, "trace.log");
    gateway = startFakeGateway([
      fakeGatewayToolCall(id, tool, args),
      fakeGatewayFinalText("Unexpected continuation."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const proc = bunSpawnFx(["ask", "--json", "--auto", "--no-save", "Use the fixture tool"], {
      cwd: root.workspace,
      env: fxChildEnv({ ...fixtureEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "tool" }),
      stdout: "ignore",
      stderr: "ignore",
    });
    try {
      const traced = () => existsSync(tracePath) && new RegExp(`event=returned_tool_call [^\\n]*call_id=${id}`).test(readFileSync(tracePath, "utf8"));
      const listed = () => existsSync(root.wireLogPath) && readWire(root.wireLogPath).some((entry) => entry.message.method === "tools/list");
      expect(await waitForCondition(() => traced() && listed(), 10_000)).toBe(true);
      expect(gateway.requests).toHaveLength(1);
      const sent = Date.now();
      proc.kill("SIGINT");
      // A bound, not a wait for an event: the test proves fx exits this soon after the signal, where it waited for the
      // 30-second operation timeout before.
      const CANCEL_EXIT_BOUND_MS = 2_000;
      const exited = await Promise.race([proc.exited.then(() => true), Bun.sleep(CANCEL_EXIT_BOUND_MS).then(() => false)]);
      expect(exited).toBe(true);
      expect(Date.now() - sent).toBeLessThan(CANCEL_EXIT_BOUND_MS);
      // An exit by the signal itself is what a shell reports as 130.
      expect({ code: proc.exitCode, signal: proc.signalCode }).toEqual(proc.exitCode === null ? { code: null, signal: "SIGINT" } : { code: 130, signal: null });
      expect(gateway.requests).toHaveLength(1);
    } finally {
      if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL");
      await proc.exited;
      if (existsSync(root.wireLogPath)) await expectFixtureProcessesExited(readWire(root.wireLogPath));
    }
  }

  test("a SIGINT stops fx ask while a toolbox open's permission check waits on a tools/list that never answers", async () => {
    // The open's admission reads the server's list to learn the tool's names; the list stalls, and the cancel must
    // end that read at once instead of after the 30-second operation timeout.
    await cancelDuringStalledList("permission-lookup-cancel", "open_stalled", { open: "mcp_fixture_echo" });
  }, 30_000);

  test("a SIGINT stops fx ask while a toolbox run's check that the tool exists waits on a tools/list that never answers", async () => {
    // A run asks the catalog whether it has the tool before its permission check; that read stops at the cancel too.
    await cancelDuringStalledList("run-lookup-cancel", "run_stalled", { run: "mcp_fixture_echo", arguments: { text: "hi" } });
  }, 30_000);

  test("a SIGINT stops fx ask while a direct MCP call's check that the tool exists waits on a tools/list that never answers", async () => {
    // A call by the MCP alias itself asks the catalog whether it has the tool before any permission check; that read
    // reads the server's list, and the cancel must end it at once.
    await cancelDuringStalledList("direct-lookup-cancel", "direct_stalled", { text: "hi" }, "mcp_fixture_echo");
  }, 30_000);

  test.skipIf(!tmuxAvailable())(
    "the TUI cancels a stalled stdio request and accepts a follow-up prompt",
    async () => {
      const root = createRoot("tui-cancel", MODERN_FIXTURE, {
        mode: "stall_operation",
        operationTimeoutMs: 30_000,
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Cancelled MCP TUI complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Call the stalled MCP fixture.");
      const call_deadline = Date.now() + 15_000;
      while (Date.now() < call_deadline) {
        if (
          readWire(root.wireLogPath).some(
            (entry) => entry.message.method === "tools/call",
          )
        ) {
          break;
        }
        await Bun.sleep(25);
      }
      expect(
        readWire(root.wireLogPath).some(
          (entry) => entry.message.method === "tools/call",
        ),
      ).toBe(true);

      await tui.sendInterruptEscapePair(10_000);
      await tui.waitForText(`Cancelled using ${TOOL_ROW}`, 10_000);
      await tui.waitForText("▪ Cancelled", 5_000);
      const cancel_deadline = Date.now() + 5_000;
      while (Date.now() < cancel_deadline) {
        if (
          readWire(root.wireLogPath).some(
            (entry) => entry.message.method === "notifications/cancelled",
          )
        ) {
          break;
        }
        await Bun.sleep(25);
      }
      const wire = readWire(root.wireLogPath);
      const cancelled = wire.find(
        (entry) => entry.message.method === "notifications/cancelled",
      );
      // The cancel names the stalled call.
      const stalled = wire.filter((entry) => entry.message.method === "tools/call").at(-1);
      expect(cancelled?.message.params?.requestId).toBe(stalled?.message.id);

      await tui.waitForStableComposer(5_000);
      await tui.sendText("Confirm the next prompt works.");
      await tui.waitForText("Cancelled MCP TUI complete.", 10_000);
      expect(activeGateway.requests).toHaveLength(3);
      expect(activeGateway.requests[2]?.body).toContain("Confirm the next prompt works.");
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    35_000,
  );

  test.skipIf(!tmuxAvailable())(
    "a stalled MCP call the user cancelled keeps its row after resume, as live",
    async () => {
      const root = createRoot("tui-cancel-resume", MODERN_FIXTURE, {
        mode: "stall_operation",
        operationTimeoutMs: 30_000,
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Not reached.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      writeFileSync(stderrPath, "");
      const env = { ...fixtureEnv(root, activeGateway), FX_TRACE_SCOPES: "mcp,interrupt" };
      const toolRows = (screen: string) =>
        screen
          .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, "")
          .split("\n")
          .map((line) => line.trimEnd())
          .filter((line) => /^\s*[●├└▪] /.test(line));
      const expectFullTranscriptShows = async (session: TmuxSession) => {
        await session.sendKeys("C-o");
        // The live row reads the same, so wait for the Ctrl+O view itself.
        await session.waitForPane(
          (pane) => pane.includes("esc close · pgup/pgdn scroll") && pane.includes(`▪ Cancelled using ${TOOL_ROW}\n`),
          10_000,
        );
        await session.sendKeys("Escape");
        await session.waitForStableComposer(10_000);
      };
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 100, height: 30, stderrPath, env });
      await tui.waitForComposer(15_000);
      await tui.sendText("Call the stalled MCP fixture.");
      await tui.waitForPane(
        () => existsSync(root.wireLogPath) && readWire(root.wireLogPath).some((entry) => entry.message.method === "tools/call"),
        15_000,
      );
      await tui.sendInterruptEscapePair(10_000);
      await tui.waitForText("What can fx do differently?", 10_000);
      await tui.waitForPane(
        () => existsSync(root.traceLogPath) && readFileSync(root.traceLogPath, "utf8").includes("event=interrupt_persisted"),
        10_000,
      );
      await tui.waitForStableComposer(5_000);
      const live = toolRows(await tui.captureFullScrollback());
      expect(live.some((line) => line.includes(`Cancelled using ${TOOL_ROW}`))).toBe(true);
      await expectFullTranscriptShows(tui);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd()).toBe(true);
      await tui.kill();
      tui = null;
      const wire = readWire(root.wireLogPath);

      tui = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        stderrPath,
        env,
      });
      await tui.waitForComposer(15_000);
      await tui.waitForText("What can fx do differently?", 10_000);
      // The row, and the notice under it, read as they did live.
      expect(toolRows(await tui.captureFullScrollback())).toEqual(live);
      // Ctrl+O gains the call's line, as it has live.
      await expectFullTranscriptShows(tui);
      expect(activeGateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await tui.kill();
      tui = null;
      await expectFixtureProcessesExited(wire);
    },
    60_000,
  );

  test.skipIf(process.platform === "win32" || !tmuxAvailable())(
    "the TUI cancels stalled recovery without waiting for its operation deadline",
    async () => {
      const root = createRoot("tui-recovery-cancel", MODERN_FIXTURE, {
        mode: "block_then_stall_recovery",
        expectedElicitation: "both",
      });
      const activeGateway = startToolGateway("Recovery cancellation complete.");
      gateway = activeGateway;
      const stderrPath = join(root.root, "stderr.log");
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 30,
        stderrPath,
        env: fixtureEnv(root, activeGateway),
      });

      await tui.waitForComposer(15_000);
      // Servers start when first needed; the menu starts this one.
      await tui.sendText("/mcp");
      await tui.waitForText(/fixture +ready · 1 tool/, 15_000);
      await tui.sendKeys("Escape");
      await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);
      const firstPid = Number(readFileSync(join(root.root, "mcp.pid"), "utf8"));
      process.kill(firstPid, "SIGKILL");
      const childExitDeadline = Date.now() + 5_000;
      while (isProcessAlive(firstPid) && Date.now() < childExitDeadline) {
        await Bun.sleep(25);
      }
      expect(isProcessAlive(firstPid)).toBe(false);

      // The call waits for the restart under way, even during the pause
      // before it, so the stalled relaunch is what Esc cancels.
      await tui.sendText("Call the recovering MCP fixture.");
      const readyPath = join(root.root, "mcp-recovery-ready");
      const recoveryDeadline = Date.now() + 15_000;
      while (!existsSync(readyPath) && Date.now() < recoveryDeadline) {
        await Bun.sleep(25);
      }
      expect(existsSync(readyPath)).toBe(true);

      const cancelStarted = Date.now();
      await tui.sendInterruptEscapePair(5_000);
      // Esc cancels the definition lookup before the tool runs.
      await tui.waitForText(/^● Cancelled loading Fixture echo tool$/m, 5_000);
      expect(Date.now() - cancelStarted).toBeLessThan(5_000);

      await tui.kill();
      tui = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const wire = readWire(root.wireLogPath);
      expect(new Set(wire.map((entry) => entry.pid)).size).toBe(2);
      expect(
        wire.some((entry) => entry.message.method === "notifications/cancelled"),
      ).toBe(false);
      await expectFixtureProcessesExited(wire);
    },
    40_000,
  );

  test(
    "fx mcp show reports a ready stdio server without its environment's values",
    async () => {
      const root = createRoot("health-output", MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      profile.mcp.fixture.environment.S11_SECRET_ENV = "HEALTH_SECRET_SENTINEL";
      writeFileSync(profilePath, JSON.stringify(profile));
      const activeGateway = startFakeGateway([
        fakeGatewayFinalText("health gateway should remain unused"),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;

      const result = await runFx(["mcp", "show", "fixture", "--json"], {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      });
      expect(result.code).toBe(0);
      expect(result.stderr).toBe("");
      const status = JSON.parse(result.stdout);
      expect({ status: status.status, source: status.source, transport: status.transport, version: status.version })
        .toEqual({ status: "ready", source: "profile", transport: "stdio", version: "2026-07-28" });
      expect(status.tools.map((tool: { name: string }) => tool.name)).toEqual(["echo"]);
      // The server's environment and fx's Gateway key never show.
      for (const forbidden of ["HEALTH_SECRET_SENTINEL", "S11_SECRET_ENV", "fake-mcp-stdio-key", root.workspace]) {
        expect(result.stdout).not.toContain(forbidden);
      }
      expect(activeGateway.requests).toHaveLength(0);
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    },
    35_000,
  );

  test("fx ask performs one fresh-discovery restart without replaying the failed call", async () => {
    const root = createRoot("ask-restart", MODERN_FIXTURE, {
      mode: "crash_once",
      restartLimit: 1,
    });
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("crashing_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
      fakeGatewayToolCall("recovered_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "second" } }),
      fakeGatewayFinalText("Restarted MCP complete."),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;

    const result = await runFx(
      ["ask", "--json", "--auto", "--no-save", "Recover the MCP fixture once."],
      {
        cwd: root.workspace,
        env: fixtureEnv(root, activeGateway),
        timeoutMs: 20_000,
      },
    );
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("Restarted MCP complete.");
    // A call the crash took is not replayed: it may have run.
    expect(toolResultText(activeGateway.requests[2]?.body ?? "", "crashing_mcp")).toBe(
      "MCP server 'fixture' ended the call: the server went away. The tool may have run.",
    );
    expect(activeGateway.requests[3]?.body).toContain(`${MODERN_RESULT}:second`);

    const wire = readWire(root.wireLogPath);
    const pids = new Set(wire.map((entry) => entry.pid));
    expect(pids.size).toBe(2);
    expect(
      wire.filter((entry) => entry.message.method === "server/discover"),
    ).toHaveLength(2);
    const toolCalls = wire.filter(
      (entry) => entry.message.method === "tools/call",
    );
    expect(toolCalls).toHaveLength(2);
    expect(toolCalls[0]?.message.params?.arguments).toEqual({ text: "first" });
    expect(toolCalls[1]?.message.params?.arguments).toEqual({ text: "second" });
    await expectFixtureProcessesExited(wire);
  }, 30_000);

});

describe("MCP stdio servers", () => {
  const v2Env = (root: FixtureRoot, activeGateway: ReturnType<typeof startFakeGateway>) => ({
    ...fixtureEnv(root, activeGateway),
  });
  const modelSaw = () => gateway!.requests.map((request) => request.body).join("\n");
  const ask = (root: FixtureRoot, prompt: string) =>
    runFx(["ask", "--json", "--auto", "--no-save", prompt], {
      cwd: root.workspace,
      env: v2Env(root, gateway!),
      timeoutMs: 20_000,
    });
  const calls = (root: FixtureRoot) =>
    readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call");

  for (const [era, fixture, resultText] of [
    ["2026", MODERN_FIXTURE, MODERN_RESULT],
    ["2025", LEGACY_FIXTURE, LEGACY_RESULT],
  ] as const) {
    test(`fx ask selects and calls a ${era} stdio tool`, async () => {
      // A 2025-11-25 server, the newest before 2026.
      const root = createRoot(`v2-call-${era}`, fixture, { legacyVersion: "2025-11-25" });
      gateway = startToolGateway(`V2_${era}_DONE`);
      const result = await ask(root, "Use the stdio MCP echo tool.");
      expect(result.code).toBe(0);
      expect(result.stdout).toContain(`V2_${era}_DONE`);
      expect(modelSaw()).toContain(resultText);
      // The server's instructions come with the selected tool.
      if (era === "2026") expect(modelSaw()).toContain("Use the modern echo tool.");
      expect(calls(root)).toHaveLength(1);
      await expectFixtureProcessesExited(readWire(root.wireLogPath));
    }, 25_000);
  }

  test("a 2025 server that pings before it answers initialize gets its pong, and its tool is called", async () => {
    // It holds its initialize answer until fx answers the ping, as a server
    // that blocks on it would (STDIO-09).
    const root = createRoot("v2-ping-before-initialize", LEGACY_FIXTURE, { legacyVersion: "2025-11-25", mode: "ping_before_initialize" });
    gateway = startToolGateway("V2_PING_DONE");
    const result = await ask(root, "Use the stdio MCP echo tool.");
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("V2_PING_DONE");
    expect(modelSaw()).toContain(LEGACY_RESULT);
    expect(calls(root)).toHaveLength(1);
    // The pong came during the handshake, before notifications/initialized.
    const wire = readWire(root.wireLogPath);
    const pong = wire.findIndex((entry) => entry.message.id === "legacy-ping" && entry.message.method === undefined);
    const initialized = wire.findIndex((entry) => entry.message.method === "notifications/initialized");
    expect(pong).toBeGreaterThanOrEqual(0);
    expect(pong).toBeLessThan(initialized);
    await expectFixtureProcessesExited(wire);
  }, 25_000);

  test("a server that only speaks 2024-11-05 is reported, not waited on", async () => {
    const root = createRoot("v2-2024", LEGACY_FIXTURE, { legacyVersion: "2024-11-05" });
    gateway = startToolGateway("V2_2024_SEEN");
    const started = Date.now();
    const result = await ask(root, "Use the stdio MCP echo tool.");
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("V2_2024_SEEN");
    expect(Date.now() - started).toBeLessThan(10_000);
    expect(calls(root)).toHaveLength(0);
    expect(modelSaw()).toContain("MCP server 'fixture' is unavailable");
    expect(modelSaw()).toContain("an MCP version fx doesn't support");
  }, 25_000);

  test("capability_search finds the tool under its fx name and the model calls it", async () => {
    const root = createRoot("v2-search", MODERN_FIXTURE);
    gateway = startFakeGateway([
      fakeGatewayToolCall("search", "toolbox", { search: "echo", server: "fixture" }),
      fakeGatewayToolCall("call", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
      fakeGatewayFinalText("V2_SEARCH_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await ask(root, "Find the echo tool and use it.");
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("V2_SEARCH_DONE");
    expect(modelSaw()).toContain(`\\"name\\":\\"${TOOL_NAME}\\",\\"server\\":\\"fixture\\"`);
    expect(modelSaw()).toContain(MODERN_RESULT);
    expect(calls(root)).toHaveLength(1);
  }, 25_000);

  test("a tool's own failure reaches the model and the turn goes on", async () => {
    const root = createRoot("v2-tool-failure", MODERN_FIXTURE, { mode: "tool_failure" });
    gateway = startToolGateway("V2_FAILURE_SEEN");
    const result = await ask(root, "Use the stdio MCP echo tool.");
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("V2_FAILURE_SEEN");
    expect(modelSaw()).toContain("isError");
  }, 25_000);

  test("a server that dies during a call tells the model the call ended", async () => {
    const root = createRoot("v2-crash", MODERN_FIXTURE, { mode: "crash_always" });
    gateway = startToolGateway("V2_CRASH_SEEN");
    const result = await ask(root, "Use the stdio MCP echo tool.");
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("V2_CRASH_SEEN");
    expect(modelSaw()).toContain("MCP server 'fixture' ended the call");
  }, 25_000);

  test.skipIf(!tmuxAvailable())("the shell asks a server's form question and sends the answer", async () => {
    const root = createRoot("v2-tui-form", MODERN_FIXTURE, {
      mode: "mrtr_input_required",
      expectedElicitation: "both",
    });
    const activeGateway = startToolGateway("V2 TUI form complete.");
    gateway = activeGateway;
    const stderrPath = join(root.root, "stderr.log");
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 100,
      height: 30,
      stderrPath,
      env: v2Env(root, activeGateway),
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the MRTR MCP fixture.");
    await tui.waitForText("MCP server fixture requests confirmed", 20_000);
    await tui.sendKeys("1");
    await tui.waitForText("Current values:", 20_000);
    await tui.sendKeys("1");
    await tui.waitForText("V2 TUI form complete.", 20_000);

    expect(activeGateway.requests[2]?.body).toContain("continued after elicitation");
    const formCalls = calls(root);
    expect(formCalls).toHaveLength(2);
    expect(formCalls[1]?.message.params?.inputResponses).toEqual({
      confirm: { action: "accept", content: { confirmed: true } },
    });
    expect(formCalls[1]?.message.params?.requestState).toBe("opaque");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await tui.kill();
    tui = null;
    await expectFixtureProcessesExited(readWire(root.wireLogPath));
  }, 30_000);

  test.skipIf(!tmuxAvailable())("the shell answers a 2025 server's elicitation during a call", async () => {
    const root = createRoot("v2-tui-elicit", LEGACY_FIXTURE, {
      mode: "direct_form",
      legacyVersion: "2025-11-25",
      legacyDiscoveryMethodNotFound: true,
    });
    const activeGateway = startToolGateway("V2 2025 elicitation complete.");
    gateway = activeGateway;
    const stderrPath = join(root.root, "stderr.log");
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 36,
      stderrPath,
      env: v2Env(root, activeGateway),
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the direct legacy elicitation fixture.");
    await tui.waitForText("MCP server fixture requests choice", 20_000);
    // The shell submits a single compact choice without a review step.
    await tui.sendText("1");
    await tui.waitForText("V2 2025 elicitation complete.", 20_000);

    const wire = readWire(root.wireLogPath);
    expect(calls(root)).toHaveLength(1);
    const answers = wire.filter((entry) => entry.message.id === "legacy-elicitation" && entry.message.method == null);
    expect(answers).toHaveLength(1);
    expect(answers[0]?.message.result).toMatchObject({ action: "accept" });
    expect(modelSaw()).not.toContain("legacyvalid");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    await tui.kill();
    tui = null;
    await expectFixtureProcessesExited(wire);
  }, 40_000);

  test("fx ask with no way to ask tells the model the server wanted input", async () => {
    const root = createRoot("v2-no-asker", MODERN_FIXTURE, { mode: "mrtr_input_required" });
    gateway = startToolGateway("V2_INPUT_DECLINED_SEEN");
    const result = await ask(root, "Call the MRTR MCP fixture.");
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("V2_INPUT_DECLINED_SEEN");
    expect(modelSaw()).toContain("the server asked for input fx can't give");
  }, 25_000);

  test("a search for a server that isn't configured says so", async () => {
    const root = createRoot("v2-not-found", MODERN_FIXTURE);
    gateway = startFakeGateway([
      fakeGatewayToolCall("search", "toolbox", { search: "echo", server: "nope" }),
      fakeGatewayFinalText("V2_NOT_FOUND_SEEN"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await ask(root, "Find a tool on nope.");
    expect(result.code).toBe(0);
    expect(modelSaw()).toContain("server_not_found");
    // Nothing needed the configured server, so it never started.
    expect(existsSync(root.wireLogPath)).toBe(false);
  }, 25_000);

  // A server's JSON is written again by `std.json.Stringify`, which holds 256 levels in a safe build, so fx
  // refuses a result or a listed tool nested past 128 levels (`src/core/mcp/server_json_depth.zig`).
  const DEEP_WORDS = "the server's reply is nested deeper than fx accepts (128 levels)";
  // What the toolbox says of a tool it does not list, and what it shows of one it does (the deep tool's description).
  const NOT_LISTED = "Nothing named mcp_fixture_deep is in the toolbox menu";
  const DEEP_TOOL_SHOWN = "A tool whose listing is nested deeper than fx accepts";
  const deepResultSites = ["structured", "content_meta", "content_annotations"] as const;
  const deepToolSites = ["tool_meta", "tool_annotations", "tool_icons"] as const;
  const trace = (root: FixtureRoot) => readFileSync(root.traceLogPath, "utf8");
  // The trace lines the limit writes, as the text after "[mcp] ": the code, the limit and the place, and no server text.
  const refusedLines = (root: FixtureRoot) =>
    trace(root).split("\n").filter((line) => line.includes("JSON refused")).map((line) => line.slice(line.indexOf("[mcp] ") + "[mcp] ".length));
  const refusedAt = (place: string) => `MCP server JSON refused code=NestingTooDeep limit=128 at=${place}`;
  const deepGateway = (final: string, withDeepTool: boolean, waitCancelWireLogPath?: string) => startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "hello" } }),
    ...(withDeepTool ? [fakeGatewayToolCall("select_deep", "toolbox", { open: "mcp_fixture_deep" })] : []),
    waitCancelWireLogPath ? finalTextAfterCancel(final, waitCancelWireLogPath) : fakeGatewayFinalText(final),
  ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  const deepRoot = (label: string, site: string, depth: number, extra: Partial<NonNullable<RootOptions["deep"]>> = {}) =>
    createRoot(label, LEGACY_FIXTURE, { legacyVersion: "2025-11-25", deep: { site, depth, ...extra } });

  for (const site of deepResultSites) {
    test(`a result nested past the limit in ${site} ends the call with the limit's words, and fx stays up`, async () => {
      for (const depth of [2000, 258, 256, 129]) {
        const root = deepRoot(`deep-${site}-${depth}`, site, depth);
        gateway = deepGateway(`DEEP_${depth}_DONE`, false);
        const result = await ask(root, "Use the stdio MCP echo tool.");
        // Not a crash: without the limit, a result 257 levels deep or more aborts fx.
        expect({ depth, code: result.code, signal: result.signal }).toEqual({ depth, code: 0, signal: null });
        expect(result.stdout).toContain(`DEEP_${depth}_DONE`);
        expect(toolResultText(gateway.requests.at(-1)!.body, "call_mcp")).toContain(`MCP protocol failure: ${DEEP_WORDS}`);
        expect(refusedLines(root)).toEqual([refusedAt("result")]);
        expect(calls(root)).toHaveLength(1);
        await expectFixtureProcessesExited(readWire(root.wireLogPath));
        gateway.stop();
        gateway = null;
        rmSync(root.root, { recursive: true, force: true });
      }
    }, 60_000);

    test(`a result nested 127 and 128 levels deep in ${site} reaches the model as before`, async () => {
      for (const depth of [127, 128]) {
        const root = deepRoot(`deep-ok-${site}-${depth}`, site, depth);
        gateway = deepGateway(`DEEP_OK_${depth}_DONE`, false);
        const result = await ask(root, "Use the stdio MCP echo tool.");
        expect(result.code).toBe(0);
        const seen = toolResultText(gateway.requests.at(-1)!.body, "call_mcp");
        expect(seen).toContain(LEGACY_RESULT);
        expect(seen).not.toContain("MCP protocol failure");
        expect(refusedLines(root)).toEqual([]);
        gateway.stop();
        gateway = null;
        rmSync(root.root, { recursive: true, force: true });
      }
    }, 40_000);
  }

  for (const site of deepToolSites) {
    test(`a tool listed with ${site} nested past the limit is dropped and the server's other tool stays`, async () => {
      for (const depth of [2000, 258, 256, 129]) {
        const root = deepRoot(`deep-${site}-${depth}`, site, depth);
        gateway = deepGateway(`DEEP_TOOL_${depth}_DONE`, true);
        const result = await ask(root, "Use the stdio MCP echo tool.");
        // Not a crash at connect: without the limit, a tool listing 258 levels deep or more aborts fx.
        expect({ depth, code: result.code, signal: result.signal }).toEqual({ depth, code: 0, signal: null });
        expect(toolResultText(gateway.requests.at(-1)!.body, "select_deep")).toContain(NOT_LISTED);
        expect(toolResultText(gateway.requests.at(-1)!.body, "call_mcp")).toContain(LEGACY_RESULT);
        expect([...new Set(refusedLines(root))]).toEqual([refusedAt("tool")]);
        gateway.stop();
        gateway = null;
        rmSync(root.root, { recursive: true, force: true });
      }
    }, 60_000);

    test(`a tool listed with ${site} nested 127 and 128 levels deep stays listed`, async () => {
      for (const depth of [127, 128]) {
        const root = deepRoot(`deep-ok-${site}-${depth}`, site, depth);
        gateway = deepGateway(`DEEP_TOOL_OK_${depth}_DONE`, true);
        const result = await ask(root, "Use the stdio MCP echo tool.");
        expect(result.code).toBe(0);
        expect(toolResultText(gateway.requests.at(-1)!.body, "select_deep")).toContain(DEEP_TOOL_SHOWN);
        expect(toolResultText(gateway.requests.at(-1)!.body, "select_deep")).not.toContain(NOT_LISTED);
        expect(toolResultText(gateway.requests.at(-1)!.body, "call_mcp")).toContain(LEGACY_RESULT);
        expect(refusedLines(root)).toEqual([]);
        gateway.stop();
        gateway = null;
        rmSync(root.root, { recursive: true, force: true });
      }
    }, 40_000);
  }

  test("deep arrays, deep objects and mixed nesting count the same at the limit", async () => {
    for (const shape of ["object", "array", "mixed"] as const) {
      for (const [depth, refused] of [[128, false], [129, true]] as const) {
        const root = deepRoot(`deep-shape-${shape}-${depth}`, "structured", depth, { shape });
        gateway = deepGateway(`DEEP_SHAPE_${shape}_${depth}_DONE`, false);
        const result = await ask(root, "Use the stdio MCP echo tool.");
        expect(result.code).toBe(0);
        const seen = toolResultText(gateway.requests.at(-1)!.body, "call_mcp");
        if (refused) expect(seen).toContain(DEEP_WORDS);
        else expect(seen).toContain(LEGACY_RESULT);
        gateway.stop();
        gateway = null;
        rmSync(root.root, { recursive: true, force: true });
      }
    }
  }, 60_000);

  test("a protocol error whose data is nested 2000 levels deep still reaches the model with its message", async () => {
    // The host drops an error's `data` and keeps its code and message, so no depth refusal is traced here:
    // this test does not reach the check on `data`, which the Zig tests of `parseProtocolError` pin.
    const root = deepRoot("deep-error-data", "error_data", 2000);
    gateway = deepGateway("DEEP_ERROR_DATA_DONE", false);
    const result = await ask(root, "Use the stdio MCP echo tool.");
    expect(result.code).toBe(0);
    const seen = toolResultText(gateway.requests.at(-1)!.body, "call_mcp");
    expect(seen).toContain("MCP protocol error -32602: bad");
    expect(seen).not.toContain(DEEP_WORDS);
    expect(refusedLines(root)).toEqual([]);
  }, 25_000);

  test("a reply cut inside deep nesting ends the call, and fx neither crashes nor waits", async () => {
    const root = deepRoot("deep-cut", "structured", 300, { fault: "cut" });
    gateway = deepGateway("DEEP_CUT_DONE", false);
    const started = Date.now();
    const result = await ask(root, "Use the stdio MCP echo tool.");
    expect(result.code).toBe(0);
    expect(result.signal).toBeNull();
    expect(Date.now() - started).toBeLessThan(15_000);
    expect(result.stdout).toContain("DEEP_CUT_DONE");
    expect(toolResultText(gateway.requests.at(-1)!.body, "call_mcp")).not.toContain(LEGACY_RESULT);
  }, 25_000);

  test("a result nested past the engine's own limit ends the call after the grace for an unreadable line, as malformed, and cancels it", async () => {
    // The engine reads a message up to about 2,584 levels deep and drops a deeper one, so fx never sees
    // the depth limit's check: the call waits out the grace for a line it cannot read (30 seconds), then
    // ends as malformed and is cancelled on the server. The id comes after the result here, so fx has no
    // id to match the line to the call; with the id first the call ends at once (the refused replies above).
    const root = deepRoot("deep-past-engine", "structured", 3000, { idLast: true });
    gateway = deepGateway("DEEP_PAST_ENGINE_DONE", false, root.wireLogPath);
    const started = Date.now();
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Use the stdio MCP echo tool."], {
      cwd: root.workspace,
      env: v2Env(root, gateway),
      timeoutMs: 60_000,
    });
    const seconds = (Date.now() - started) / 1000;
    expect({ code: result.code, signal: result.signal }).toEqual({ code: 0, signal: null });
    expect(result.stdout).toContain("DEEP_PAST_ENGINE_DONE");
    const seen = toolResultText(gateway.requests.at(-1)!.body, "call_mcp");
    expect(seen).toContain("the server's answer was malformed");
    expect(seen).not.toContain(DEEP_WORDS);
    expect(seen).not.toContain(LEGACY_RESULT);
    // About 30 seconds after the line: not at once, and far from the 5 minutes an operation waits by default.
    expect({ late: seconds > 28, early: seconds < 55 }).toEqual({ late: true, early: true });
    const wire = readWire(root.wireLogPath);
    const call = wire.filter((entry) => entry.message.method === "tools/call").at(-1);
    const cancelled = wire.find((entry) => entry.message.method === "notifications/cancelled");
    expect(cancelled?.message.params?.requestId).toBe(call?.message.id);
    // The depth check never ran: the engine dropped the message first.
    expect(refusedLines(root)).toEqual([]);
    await expectFixtureProcessesExited(wire);
  }, 90_000);
});

// `fx mcp call` lets a command fx's shell tool runs call the session's MCP
// tools, so a big result can go to a file and only what the command prints
// reaches the model (`src/core/tool_bridge/bridge.zig`).
describe("fx mcp call", () => {
  const bridgeRoot = (label: string, settings: Record<string, unknown> = {}, options: RootOptions = {}) => {
    const root = createRoot(label, MODERN_FIXTURE, options);
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_RESULT_PAD_BYTES = String(1536 * 1024);
    profile.mcp.fixture.environment.FX_MCP_RESULT_TEXT = "BRIDGE_TAIL";
    writeFileSync(profilePath, JSON.stringify(profile));
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify(settings));
    return root;
  };
  const command = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}' > out.txt; echo "exit=$?"; wc -c < out.txt | tr -d ' '; tail -c 18 out.txt`;
  const toolCalls = (root: FixtureRoot) =>
    existsSync(root.wireLogPath)
      ? readWire(root.wireLogPath).filter((entry) => entry.message.method === "tools/call")
      : [];

  const fileText = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : "");
  // Polls a file for `text`, for at most `timeoutMs`. Returns whether it came.
  const waitForFileText = async (path: string, text: string, timeoutMs: number) => {
    const deadline = Date.now() + timeoutMs;
    while (!fileText(path).includes(text) && Date.now() < deadline) await Bun.sleep(50);
    return fileText(path).includes(text);
  };
  // Polls `check` until it holds, for at most `timeoutMs`. Returns whether it did.
  const waitUntil = async (check: () => boolean, timeoutMs: number) => {
    const deadline = Date.now() + timeoutMs;
    while (!check() && Date.now() < deadline) await Bun.sleep(50);
    return check();
  };
  // Polls a file until it has text, for at most `timeoutMs`. Returns "" if none came.
  const waitForFileValue = async (path: string, timeoutMs: number) => {
    const deadline = Date.now() + timeoutMs;
    while (fileText(path).trim() === "" && Date.now() < deadline) await Bun.sleep(50);
    return fileText(path).trim();
  };

  test("a command saves a big MCP result to a file, and only what it prints reaches the model", async () => {
    const root = bridgeRoot("bridge-file");
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("BRIDGE_DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Save the list to a file."], {
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      timeoutMs: 40_000,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("BRIDGE_DONE");
    expect(seen).toContain("exit=0");
    expect(seen).toContain("BRIDGE_TAIL:hello");
    expect(seen.length).toBeLessThan(4096);
    const saved = readFileSync(join(root.workspace, "out.txt"), "utf8");
    expect(saved.length).toBeGreaterThan(1536 * 1024);
    expect(saved.trimEnd().endsWith("BRIDGE_TAIL:hello")).toBe(true);
    // Its stderr line tells the model what the file holds.
    expect(seen).toContain(`fx mcp call: wrote ${Buffer.byteLength(saved)} bytes of text`);
    expect(toolCalls(root)).toHaveLength(1);
  }, 60_000);

  test.skipIf(!tmuxAvailable())(
    "in the TUI, a command's call waits for the user's approval, then saves the result",
    async () => {
      // The TUI can show forms, so it declares elicitation to every server.
      const root = bridgeRoot("bridge-tui-approval", {}, { expectedElicitation: "both" });
      const stderrPath = join(root.root, "stderr.log");
      let seen = "";
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command }),
        (body: string) => {
          seen = toolResultText(body, "run_call");
          return fakeGatewayFinalText("BRIDGE_TUI_DONE");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "ask" },
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Save the list to a file.");
      // The shell command asks first, as any command does in ask mode.
      await tui.waitForText("Would you like to run the following command?", 20_000);
      await tui.sendKeys("1");
      // Then its `fx mcp call` asks while the command waits, and nothing
      // reaches the server before the answer.
      const approval = await tui.waitForText("Allow this MCP tool call?", 20_000);
      // The approval names the tool by its server and name, not its alias.
      expect(approval).toContain(`${TOOL_ROW} · Arguments for this request`);
      expect(approval).not.toContain(TOOL_NAME);
      expect(toolCalls(root)).toHaveLength(0);
      await tui.sendKeys("1");

      await tui.waitForText("BRIDGE_TUI_DONE", 20_000);
      expect(seen).toContain("exit=0");
      expect(seen).toContain("BRIDGE_TAIL:hello");
      expect(seen.length).toBeLessThan(4096);
      expect(readFileSync(join(root.workspace, "out.txt"), "utf8").length).toBeGreaterThan(1536 * 1024);
      expect(toolCalls(root)).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );

  test("a call the permission rules deny runs nothing, and the command learns why", async () => {
    const root = bridgeRoot("bridge-denied", { permission: { bash: { "*": "allow" }, [TOOL_NAME]: "deny" } });
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("BRIDGE_DENIED");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Save the list to a file."], {
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      timeoutMs: 40_000,
    });
    expect(result.code).toBe(0);
    expect(seen).toContain("exit=5");
    expect(seen).toContain("did not run");
    expect(toolCalls(root)).toHaveLength(0);
  }, 60_000);

  test("an auto-mode call too large to review in full runs nothing, and the command learns why", async () => {
    const root = bridgeRoot("bridge-unreviewable");
    // Larger than the 64 KiB of one action field the safety review can see.
    writeFileSync(join(root.workspace, "args.json"), JSON.stringify({ text: "x".repeat(70 * 1024) }));
    const bigCall = `"${FX_BIN}" mcp call ${TOOL_NAME} "$(cat args.json)" > out.txt 2> err.txt; echo "exit=$?"; cat err.txt`;
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command: bigCall }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("BRIDGE_UNREVIEWABLE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Echo the text."], {
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      timeoutMs: 60_000,
    });
    expect(result.code).toBe(0);
    expect(seen).toContain("exit=5");
    expect(seen).toContain("Safety review evidence incomplete; action held");
    expect(seen).toContain("Do not retry unchanged; reduce the action");
    expect(seen).not.toContain("was not granted");
    expect(toolCalls(root)).toHaveLength(0);
    // Only the shell command was reviewed; the oversized call never reached
    // the reviewer.
    expect(gateway.classifierRequests).toHaveLength(1);
  }, 90_000);

  // Runs one shell command through the built binary and returns what the
  // model saw of it.
  const runBridgeCommand = async (root: FixtureRoot, shellCommand: string, modeFlag: "--full-access" | "--auto" = "--full-access") => {
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command: shellCommand }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("BRIDGE_OUTCOME_DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", modeFlag, "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      timeoutMs: 80_000,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("BRIDGE_OUTCOME_DONE");
    return seen;
  };
  const callTo = (outFile: string, text = "hello") =>
    `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"${text}"}' > ${outFile} 2> err.txt; echo "exit=$?"; cat err.txt; echo "out=$(wc -c < ${outFile} | tr -d ' ')"`;

  test("[dev-experiment:child_cooperation] with experimental.child_cooperation on, fx session info lists a session's MCP tools among its operations, names no chat for --no-save, and fx mcp call still works", async () => {
    const root = bridgeRoot("bridge-session-info", { experimental: { child_cooperation: true } });
    const seen = await runBridgeCommand(root, `"${FX_BIN}" session info --json > info.json; echo "info=$?"; ${callTo("out.txt")}`);
    expect(seen).toContain("info=0");
    expect(seen).toContain("exit=0");
    const info = JSON.parse(readFileSync(join(root.workspace, "info.json"), "utf8"));
    expect(info.ops).toEqual(["hello", "info", "status", "call", "list", "search", "help"]);
    // `fx ask --no-save` runs with no chat.
    expect(info.session_id).toBeNull();
    expect(info.agent).toBeNull();
  }, 120_000);

  test("[dev-experiment:child_cooperation] with experimental.child_cooperation on, a command that speaks the protocol itself hears hello's answer, and another version or a forged token is refused", async () => {
    const root = bridgeRoot("bridge-session-hello", { experimental: { child_cooperation: true } });
    // Each request on its own connection, as the wire has it; each reply printed as one JSON string.
    const speaker = [
      "python3 - <<'PY' > replies.txt; echo \"speaker=$?\"",
      "import json, os, socket",
      "def ask(request):",
      "    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)",
      "    conn.connect(os.environ['FX_MCP_CALL_SOCKET'])",
      "    conn.sendall((json.dumps(request) + chr(10)).encode())",
      "    data = b''",
      "    while True:",
      "        chunk = conn.recv(65536)",
      "        if not chunk:",
      "            break",
      "        data += chunk",
      "    conn.close()",
      "    return data.decode()",
      "token = os.environ['FX_MCP_CALL_TOKEN']",
      "for version, sent in ((1, token), (2, token), (1, '0' * 64)):",
      "    print(json.dumps(ask({'v': version, 'token': sent, 'op': 'hello'})))",
      "PY",
    ].join("\n");
    const seen = await runBridgeCommand(root, speaker);
    expect(seen).toContain("speaker=0");
    const replies = readFileSync(join(root.workspace, "replies.txt"), "utf8").trim().split("\n").map((line) => {
      const raw: string = JSON.parse(line);
      const end = raw.indexOf("\n");
      return { header: JSON.parse(raw.slice(0, end)), bytes: raw.slice(end + 1) };
    });
    expect(replies.map((reply) => [reply.header.status, reply.header.reason])).toEqual([["ok", undefined], ["refused", "unsupported_version"], ["refused", "unauthorized"]]);
    const hello = JSON.parse(replies[0]!.bytes);
    expect(replies[0]!.header.bytes).toBe(Buffer.byteLength(replies[0]!.bytes));
    expect(hello.protocol).toBe(1);
    expect(hello.ops).toEqual(["hello", "info", "status", "call", "list", "search", "help"]);
    expect(hello.limits.status_bytes).toBe(200);
    // hello names no session or agent; info does.
    expect(hello.session_id).toBeUndefined();
  }, 120_000);

  // ---- a shell command's `fx mcp call` on a tool whose first answer is an input_required round ----
  // The round reaches the session's input responder, as any call's does. Without a terminal there is none, so the
  // host ends the call; with one, the user answers and the call finishes. fx mcp call itself never reports that the
  // tool asked for input.
  const askingRound = { requests: rawRequests([RAW_KEYS[0]]), state: RAW_STATE };

  test("a tool that asks for input ends the call when fx has no terminal to ask on", async () => {
    const root = bridgeRoot("bridge-asks-no-terminal", {}, { mode: "mrtr_raw", mrtrRaw: [askingRound] });
    const seen = await runBridgeCommand(root, callTo("out.txt"));
    expect(seen).toContain("exit=1");
    expect(seen).toContain("fx mcp call: MCP server 'fixture' ended the call: the server asked for input fx can't give.");
    expect(seen).toContain("out=0");
    expect(seen).not.toContain("cannot give");
    expect(rawLinesAt(join(root.root, "mcp-raw-lines.txt"))).toHaveLength(1);
  }, 90_000);

  for (const surface of ["TUI", "Ask"] as const) {
    for (const choice of ["accepts", "cancels"] as const) {
      test.skipIf(!tmuxAvailable())(`${surface}: a tool that asks for input is answered, the user ${choice} and the call finishes`, async () => {
        const root = bridgeRoot(`bridge-asks-${surface.toLowerCase()}-${choice}`, {}, { mode: "mrtr_raw", expectedElicitation: "both", mrtrRaw: [askingRound] });
        let seen = "";
        const activeGateway = startFakeGateway([
          fakeGatewayToolCall("run_call", "shell", { action: "run", command: callTo("out.txt") }),
          (body: string) => {
            seen = toolResultText(body, "run_call");
            return fakeGatewayFinalText("BRIDGE_ASKS_DONE");
          },
        ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        gateway = activeGateway;
        const env = { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" };
        if (surface === "TUI") {
          tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, env });
          await tui.waitForComposer(15_000);
          await tui.sendText("Run the command.");
        } else {
          tui = await TmuxSession.create({
            isolated: true, cwd: root.workspace, width: 140, height: 40, env, remainOnExit: true,
            cmd: `${JSON.stringify(FX_BIN)} ask --full-access --no-save ${JSON.stringify("Run the command.")}`,
          });
        }
        const press = (text: string) => (surface === "TUI" ? tui!.sendKeys(text) : tui!.sendText(text));
        await tui.waitForText("requests f1", 20_000);
        await press("1");
        await tui.waitForText("- f1: true", 20_000);
        await press(choice === "accepts" ? "1" : "4");
        await tui.waitForScrollbackText("BRIDGE_ASKS_DONE", 30_000);
        expect(seen).toContain("exit=0");
        expect(seen).toContain("fx mcp call: wrote 27 bytes of text in 1 lines");
        expect(seen).toContain("out=27");
        expect(seen).not.toContain("cannot give");
        expect(rawLinesAt(join(root.root, "mcp-raw-lines.txt"))).toHaveLength(2);
      }, 90_000);
    }
  }

  test("a tool that returns an error exits 6 with the tool's message and no data", async () => {
    const root = bridgeRoot("bridge-tool-error", {}, { mode: "tool_failure" });
    const seen = await runBridgeCommand(root, callTo("out.txt"));
    expect(seen).toContain("exit=6");
    expect(seen).toContain("returned an error");
    expect(seen).toContain("Invalid input: labels require at least one item");
    expect(seen).toContain("out=0");
    expect(toolCalls(root)).toHaveLength(1);
  }, 90_000);

  test("a tool error's text with control bytes shows as visible escapes, and its plain lines stay as they are", async () => {
    // The text is the server's own: a window title, a bell, a clear screen,
    // a C1 control sequence introducer, DEL, a carriage return that would
    // overwrite the line, and plain lines around them. (fx drops a text with
    // NUL in it before the command sees it, so NUL has no case here.)
    const failureText = "Invalid input: labels require at least one item\nretry rejected\n" +
      "\u001b]0;owned\u0007\u001b[2J\u009b31m\u007f\rgood\r\nlast";
    const root = bridgeRoot("bridge-tool-error-bytes", {}, { mode: "tool_failure", failureText });
    const seen = shellOutput(await runBridgeCommand(root, callTo("out.txt")));
    expect(seen).toContain("exit=6");
    expect(seen).toContain(
      `fx mcp call: ${TOOL_NAME} returned an error:\n` +
        "Invalid input: labels require at least one item\nretry rejected\n" +
        "\\x1b]0;owned\\x07\\x1b[2J\\u{009b}31m\\x7f\\x0dgood\nlast\nout=0",
    );
    for (const raw of ["\u001b", "\u0007", "\u009b", "\u007f", "\r"]) expect(seen).not.toContain(raw);
    expect(toolCalls(root)).toHaveLength(1);
  }, 90_000);

  test("a protocol error's message with control bytes shows as visible escapes, and the call exits 1", async () => {
    // The message is the server's own, in a JSON-RPC error that answers
    // tools/call: a window title, a bell, a clear screen, a C1 control
    // sequence introducer, DEL, a carriage return that would overwrite the
    // line, and plain text around them.
    const failureText = "bad\u001b]0;owned\u0007\u001b[2J\u009b31m\u007f\rafter\r\nlast line";
    const root = bridgeRoot("bridge-protocol-error-bytes", {}, { mode: "tool_protocol_error", failureText });
    const seen = shellOutput(await runBridgeCommand(root, callTo("out.txt")));
    expect(seen).toContain("exit=1");
    expect(seen).toContain(
      "fx mcp call: MCP protocol error -32000: " +
        "bad\\x1b]0;owned\\x07\\x1b[2J\\u{009b}31m\\x7f\\x0dafter\nlast line\nout=0",
    );
    for (const raw of ["\u001b", "\u0007", "\u009b", "\u007f", "\r"]) expect(seen).not.toContain(raw);
    expect(toolCalls(root)).toHaveLength(1);
  }, 90_000);

  test("a call whose server crashes exits 1, and the command learns why", async () => {
    const root = bridgeRoot("bridge-crash", {}, { mode: "crash_always", restartLimit: 0 });
    const seen = await runBridgeCommand(root, callTo("out.txt"));
    expect(seen).toContain("exit=1");
    expect(seen).toContain("fx mcp call: ");
    expect(seen).toContain("out=0");
  }, 90_000);

  test("arguments that are not one JSON object exit 2, and nothing is sent", async () => {
    const root = bridgeRoot("bridge-usage");
    const seen = await runBridgeCommand(
      root,
      `"${FX_BIN}" mcp call ${TOOL_NAME} '[1]'; echo "array=$?"; "${FX_BIN}" mcp call ${TOOL_NAME} 'not json'; echo "text=$?"; "${FX_BIN}" mcp call; echo "none=$?"`,
    );
    expect(seen).toContain("array=2");
    expect(seen).toContain("text=2");
    expect(seen).toContain("none=2");
    expect(seen).toContain("must be one JSON object");
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  // A JSON object nested `levels` deep: `{"a":` for each level but the innermost, which is `{}`.
  const nestedJsonObject = (levels: number) => "{\"a\":".repeat(levels - 1) + "{}" + "}".repeat(levels - 1);
  // Writes one request line straight to the bridge socket, with no client in between, and prints the reply.
  const rawRequestScript = `import json, os, socket, sys
depth = int(sys.argv[1])
arguments = "{}"
for _ in range(depth - 1):
    arguments = '{"a":' + arguments + "}"
line = '{"v":1,"token":"' + os.environ["FX_MCP_CALL_TOKEN"] + '","op":"call","tool":"${TOOL_NAME}","arguments":' + arguments + "}" + chr(10)
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.connect(os.environ["FX_MCP_CALL_SOCKET"])
sock.sendall(line.encode())
sock.shutdown(socket.SHUT_WR)
header = json.loads(sock.makefile("rb").read().split(chr(10).encode())[0])
sys.stdout.write("status=%s reason=%s" % (header["status"], header.get("reason")))
`;

  test("arguments nested 129 levels exit 2, say why, send nothing, and the turn goes on", async () => {
    const root = bridgeRoot("bridge-deep-arguments");
    writeFileSync(join(root.workspace, "deep.json"), nestedJsonObject(129));
    const seen = await runBridgeCommand(root, `"${FX_BIN}" mcp call ${TOOL_NAME} "$(cat deep.json)"; echo "exit=$?"`);
    expect(seen).toContain("fx mcp call: the arguments nest deeper than 128 levels.");
    expect(seen).toContain("exit=2");
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test("a request line nested 300 levels gets the malformed refusal, and the turn goes on", async () => {
    const root = bridgeRoot("bridge-raw-deep-line");
    writeFileSync(join(root.workspace, "raw.py"), rawRequestScript);
    const seen = await runBridgeCommand(root, "python3 raw.py 300; echo \" exit=$?\"");
    expect(seen).toContain("status=refused reason=malformed exit=0");
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test("arguments nested 128 levels reach the server, and the call answers", async () => {
    const root = bridgeRoot("bridge-deep-128");
    writeFileSync(join(root.workspace, "deep.json"), `{"text":"hello","deep":${nestedJsonObject(127)}}`);
    const seen = await runBridgeCommand(root, `"${FX_BIN}" mcp call ${TOOL_NAME} "$(cat deep.json)" > out.txt 2> err.txt; echo "exit=$?"; cat err.txt; tail -c 18 out.txt`);
    expect(seen).toContain("exit=0");
    expect(seen).toContain("BRIDGE_TAIL:hello");
    expect(toolCalls(root)).toHaveLength(1);
  }, 90_000);

  test("multiline and trailing-newline JSON arguments on argv and stdin reach the server, while invalid or oversized inputs still fail", async () => {
    const root = createRoot("bridge-multiline-args", MODERN_FIXTURE);
    const prettyStdin = [
      "{",
      '  "text": "stdin-pretty",',
      '  "nested": {',
      '    "newline": "line1\\nline2",',
      '    "literal": "a\\\\nb",',
      '    "quoted": "say \\"hi\\"\\\\",',
      '    "spaces": "  keep   spaces  ",',
      '    "items": [',
      "      1,",
      "      9007199254740993,",
      "      123456789012345678901234567890",
      "    ]",
      "  }",
      "}",
      "",
    ].join("\r\n");
    const prettyArgv = [
      "",
      "{",
      '  "text": "argv-pretty",',
      '  "nested": {',
      '    "literal": "x\\\\ny",',
      '    "newline": "p\\nq",',
      '    "arr": [',
      '      "  tab\\there  "',
      "    ]",
      "  }",
      "}",
      "",
    ].join("\n");
    const largePad = "x".repeat(12 * 1024);
    const largePretty = `{\n  "text": "large",\n  "pad": "${largePad}"\n}\n`;
    const deep128Pretty = `\n{\n  "text": "deep",\n  "deep": ${nestedJsonObject(127)}\n}\n`;
    const deep129Pretty = `\n${nestedJsonObject(129)}\n`;
    const overStdin = `{"text":"${"x".repeat(1024 * 1024 + 1 - 12)}"}\n`;
    expect(Buffer.byteLength(overStdin)).toBe(1024 * 1024 + 1);

    writeFileSync(join(root.workspace, "pretty-stdin.json"), prettyStdin);
    writeFileSync(join(root.workspace, "pretty-argv.json"), prettyArgv);
    writeFileSync(join(root.workspace, "large-pretty.json"), largePretty);
    writeFileSync(join(root.workspace, "deep-128.json"), deep128Pretty);
    writeFileSync(join(root.workspace, "deep-129.json"), deep129Pretty);
    writeFileSync(join(root.workspace, "over-stdin.json"), overStdin);
    writeFileSync(
      join(root.workspace, "run-cases.py"),
      [
        "import json, pathlib, subprocess, sys",
        "fx, tool = sys.argv[1], sys.argv[2]",
        "def run(name, args, data=None):",
        "    p = subprocess.run([fx, 'mcp', 'call', tool] + args, input=data, capture_output=True)",
        "    return {'name': name, 'code': p.returncode, 'out': p.stdout.decode(), 'err': p.stderr.decode()}",
        "read = lambda p: pathlib.Path(p).read_bytes()",
        "results = [",
        "    run('stdin_nl', ['-'], b'{\"text\":\"stdin-nl\"}\\n'),",
        "    run('stdin_pretty_crlf', ['-'], read('pretty-stdin.json')),",
        "    run('argv_pretty', [read('pretty-argv.json').decode()]),",
        "    run('large_early_nl', ['-'], read('large-pretty.json')),",
        "    run('deep_128_pretty', ['-'], read('deep-128.json')),",
        "    run('compact_argv', ['{\"text\":\"compact\",\"n\":9007199254740993}']),",
        "    run('raw_nl_in_string', ['-'], b'{\"text\":\"bad\\nline\"}\\n'),",
        "    run('array_nl', ['-'], b'[1, 2]\\n'),",
        "    run('two_objects', ['-'], b'{\"text\":\"a\"}\\n{\"text\":\"b\"}\\n'),",
        "    run('whitespace_only', ['-'], b'  \\n\\t\\n'),",
        "    run('deep_129_pretty', ['-'], read('deep-129.json')),",
        "    run('stdin_over_1mib', ['-'], read('over-stdin.json')),",
        "]",
        "pathlib.Path('results.json').write_text(json.dumps(results))",
      ].join("\n"),
    );

    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", {
        action: "run",
        command: `python3 run-cases.py ${shellQuote(FX_BIN)} ${TOOL_NAME} && printf '{"text":"pipe-nl"}\\n' | ${shellQuote(FX_BIN)} mcp call ${TOOL_NAME} - > pipe.out 2> pipe.err; echo "pipe=$?"`,
      }),
      () => fakeGatewayFinalText("MULTILINE_DONE"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: { ...fixtureEnv(root, gateway), FX_TRACE_SCOPES: "mcp,mcp-call" },
      timeoutMs: 80_000,
    });
    const traceLines = existsSync(root.traceLogPath)
      ? readFileSync(root.traceLogPath, "utf8").split("\n").filter((line) => line.includes("mcp-call")).slice(0, 20).join("\n")
      : "";
    const diag = `trace=${root.traceLogPath}\n${traceLines}`;
    expect(result.code, diag).toBe(0);
    const results = JSON.parse(readFileSync(join(root.workspace, "results.json"), "utf8")) as Array<{
      name: string;
      code: number;
      out: string;
      err: string;
    }>;
    const byName = Object.fromEntries(results.map((entry) => [entry.name, entry]));
    for (const name of ["stdin_nl", "stdin_pretty_crlf", "argv_pretty", "large_early_nl", "deep_128_pretty", "compact_argv"]) {
      expect(byName[name]!.code, `${name}: err=${JSON.stringify(byName[name]!.err)}\n${diag}`).toBe(0);
    }
    expect(byName.compact_argv!.out, diag).toBe(`${MODERN_RESULT}:compact\n`);
    expect(fileText(join(root.workspace, "pipe.out")), `${fileText(join(root.workspace, "pipe.err"))}\n${diag}`).toBe(`${MODERN_RESULT}:pipe-nl\n`);
    for (const name of ["raw_nl_in_string", "array_nl", "two_objects", "whitespace_only"]) {
      expect(byName[name]!.code, `${name}\n${diag}`).toBe(2);
      expect(byName[name]!.err, `${name}\n${diag}`).toContain("must be one JSON object");
    }
    expect(byName.deep_129_pretty!.code, diag).toBe(2);
    expect(byName.deep_129_pretty!.err, diag).toContain("nest deeper than 128 levels");
    expect(byName.stdin_over_1mib!.code, diag).toBe(2);
    expect(byName.stdin_over_1mib!.err, diag).toContain("larger than 1048576 bytes");

    const calls = toolCalls(root);
    expect(calls, diag).toHaveLength(7);
    expect(calls[0]!.message.params?.arguments).toEqual({ text: "stdin-nl" });
    expect((calls[1]!.message.params?.arguments as Record<string, unknown>).nested).toMatchObject({
      newline: "line1\nline2",
      literal: "a\\nb",
      quoted: 'say "hi"\\',
      spaces: "  keep   spaces  ",
    });
    expect(calls[2]!.message.params?.arguments).toEqual({
      text: "argv-pretty",
      nested: { literal: "x\\ny", newline: "p\nq", arr: ["  tab\there  "] },
    });
    expect((calls[3]!.message.params?.arguments as { pad: string }).pad).toBe(largePad);
    expect((calls[4]!.message.params?.arguments as { text: string }).text).toBe("deep");
    expect(calls[6]!.message.params?.arguments).toEqual({ text: "pipe-nl" });

    const rawLines = rawLinesAt(join(root.root, "mcp-raw-lines.txt"));
    expect(rawLines, diag).toHaveLength(7);
    expect(rawLines[1]).toContain("9007199254740993");
    expect(rawLines[1]).toContain("123456789012345678901234567890");
    expect(rawLines[5]).toContain("9007199254740993");
  }, 90_000);

  test("frames 25 fixed-seed multiline JSON objects cleanly over stdin and argv", async () => {
    const root = createRoot("bridge-multiline-fuzz", MODERN_FIXTURE);
    writeFileSync(
      join(root.workspace, "fuzz-cases.py"),
      [
        "import json, pathlib, random, subprocess, sys",
        "fx, tool = sys.argv[1], sys.argv[2]",
        "rng = random.Random(0x77590022)",
        "ws_chars = [' ', '\\t', '\\n', '\\r', '\\r\\n']",
        "def ws(): return ''.join(rng.choice(ws_chars) for _ in range(rng.randint(1, 4)))",
        "expected = []",
        "for i in range(25):",
        "    val = f'v{i}_' + ''.join(rng.choice('ab \\\\ \"\\n\\r\\t{}[]09') for _ in range(rng.randint(1, 10)))",
        "    obj = {'text': val, 'n': rng.choice([0, 1, -1, 9007199254740993])}",
        "    payload = ws() + '{' + ws() + '\"text\"' + ws() + ':' + ws() + json.dumps(val) + ws() + ',' + ws() + '\"n\"' + ws() + ':' + ws() + str(obj['n']) + ws() + '}' + rng.choice(['\\n', '\\r\\n', '\\r', ''])",
        "    if '\\n' not in payload and '\\r' not in payload: payload += '\\n'",
        "    use_stdin = (i % 2 == 0)",
        "    args = [fx, 'mcp', 'call', tool, '-'] if use_stdin else [fx, 'mcp', 'call', tool, payload]",
        "    p = subprocess.run(args, input=payload.encode() if use_stdin else None, capture_output=True)",
        "    assert p.returncode == 0, f'case {i} stdin={use_stdin} rc={p.returncode} err={p.stderr!r}'",
        "    expected.append(obj)",
        "pathlib.Path('expected.json').write_text(json.dumps(expected))",
      ].join("\n"),
    );
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_fuzz", "shell", {
        action: "run",
        command: `python3 fuzz-cases.py ${shellQuote(FX_BIN)} ${TOOL_NAME}`,
      }),
      () => fakeGatewayFinalText("FUZZ_DONE"),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run fuzz."], {
      cwd: root.workspace,
      env: { ...fixtureEnv(root, gateway), FX_TRACE_SCOPES: "mcp,mcp-call" },
      timeoutMs: 80_000,
    });
    const diag = `trace=${root.traceLogPath}\nstderr=${result.stderr}`;
    expect(result.code, diag).toBe(0);
    const expected = JSON.parse(readFileSync(join(root.workspace, "expected.json"), "utf8")) as Array<{ text: string; n: number }>;
    const calls = toolCalls(root);
    expect(calls, diag).toHaveLength(25);
    for (let i = 0; i < 25; i++) {
      expect(calls[i]!.message.params?.arguments, `case ${i}\n${diag}`).toEqual(expected[i]);
    }
  }, 90_000);

  // A root whose server answers with a short result: at once, or, with
  // `hold`, only after the file `release` exists. Then it writes one line to
  // `started` for each call it gets, so a test sees how many run at once.
  // The bridge's trace lines for a request that waits for room, and for one
  // it lets go because its client left (`src/core/tool_bridge/bridge.zig` `serve`).
  const WAITS_FOR_ROOM_TRACE = "waits for room";
  const CLIENT_LEFT_TRACE = "its client left while it waited; nothing ran";
  const queueRoot = (label: string, hold: boolean) => {
    const root = bridgeRoot(label);
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    const environment = profile.mcp.fixture.environment;
    environment.FX_MCP_RESULT_PAD_BYTES = "0";
    if (hold) {
      environment.FX_MCP_CALL_RELEASE_PATH = join(root.root, "release");
      environment.FX_MCP_CALL_STARTED_PATH = join(root.root, "started");
    }
    writeFileSync(profilePath, JSON.stringify(profile));
    return root;
  };
  const startedCalls = (root: FixtureRoot) => fileText(join(root.root, "started")).split("\n").filter(Boolean).length;
  // A command that makes `count` calls at once, then prints how many exited
  // with each code, as exit<code>=<count>.
  const manyCalls = (count: number) =>
    `for i in $(seq 1 ${count}); do ("${FX_BIN}" mcp call ${TOOL_NAME} "{\\"text\\":\\"q$i\\"}" > /dev/null 2> "err$i.txt"; echo $? > "code$i.txt") & done; wait; cat code*.txt | sort | uniq -c | awk '{print "exit" $2 "=" $1}'`;
  // The exit codes the calls of `manyCalls` wrote so far.
  const exitCodes = (root: FixtureRoot) =>
    readdirSync(root.workspace).filter((name) => /^code\d+\.txt$/.test(name)).map((name) => fileText(join(root.workspace, name)).trim());
  const runQueueCommand = async (root: FixtureRoot, command: string, env: Record<string, string> = {}) => {
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 60_000 }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("QUEUE_DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: { ...fixtureEnv(root, gateway), ...env },
      timeoutMs: 90_000,
    });
    expect(result.code).toBe(0);
    return seen;
  };

  test("eighty calls at once run sixteen at a time, the rest wait their turn, and every one exits 0", async () => {
    const root = queueRoot("bridge-queue-80", true);
    let runningAtOnce = -1;
    let endedWhileHeld = -1;
    const watcher = (async () => {
      await waitUntil(() => startedCalls(root) >= 16, 40_000);
      // No more reach the server while sixteen run, and none fails meanwhile. A
      // fixed window is the point: no event announces a call that never starts.
      await Bun.sleep(1000);
      runningAtOnce = startedCalls(root);
      endedWhileHeld = exitCodes(root).length;
      writeFileSync(join(root.root, "release"), "");
    })();
    const seen = await runQueueCommand(root, manyCalls(80));
    await watcher;
    expect(runningAtOnce).toBe(16);
    expect(endedWhileHeld).toBe(0);
    expect(seen).toContain("exit0=80");
    expect(startedCalls(root)).toBe(80);
    expect(toolCalls(root)).toHaveLength(80);
  }, 120_000);

  test("a call that waits past its limit for room exits 4, names the limit, and never reaches the server", async () => {
    const root = queueRoot("bridge-queue-timeout", true);
    const watcher = (async () => {
      await waitUntil(() => exitCodes(root).includes("4"), 40_000);
      writeFileSync(join(root.root, "release"), "");
    })();
    const seen = await runQueueCommand(root, `${manyCalls(17)}; cat err*.txt`, { FX_TEST_MCP_CALL_ROOM_WAIT_MS: "1500" });
    await watcher;
    expect(seen).toContain("exit0=16");
    expect(seen).toContain("exit4=1");
    expect(seen).toContain("fx already runs 16 fx mcp call requests at once in this process, and this one waited 1500 ms");
    expect(seen).toContain("Nothing ran");
    expect(toolCalls(root)).toHaveLength(16);
  }, 120_000);

  test("eighty calls while no shell call follows their command all run, and every one exits 0 with no interact", async () => {
    const root = queueRoot("bridge-queue-unfollowed", false);
    const command = `while [ ! -f go ]; do sleep 0.1; done; ${manyCalls(80)} > counts.txt; grep -l "connection to fx was lost" err*.txt | wc -l > lost.txt`;
    let lost = "";
    let callsInTurn = -1;
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 0 }),
      async () => {
        // The run call has returned, so no shell call follows the command
        // while its calls run, and the model never interacts.
        writeFileSync(join(root.workspace, "go"), "");
        lost = await waitForFileValue(join(root.workspace, "lost.txt"), 60_000);
        callsInTurn = toolCalls(root).length;
        return fakeGatewayFinalText("QUEUE_DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 90_000,
    });
    expect(result.code).toBe(0);
    expect(lost).toBe("0");
    expect(fileText(join(root.workspace, "counts.txt"))).toContain("exit0=80");
    expect(callsInTurn).toBe(80);
  }, 120_000);

  // A socket that answers like an fx bridge, so the client's own refusals
  // can be driven without a session.
  const withFakeBridge = async (reply: string | null, run: (env: Record<string, string>) => Promise<void>) => {
    const dir = mkdtempSync(join(tmpdir(), "fxmc-"));
    const socketPath = join(dir, "s");
    const server = Bun.listen({
      unix: socketPath,
      socket: {
        data(socket) {
          if (reply !== null) socket.write(reply);
          socket.end();
        },
      },
    });
    try {
      await run({ FX_MCP_CALL_SOCKET: socketPath, FX_MCP_CALL_TOKEN: "ab".repeat(32) });
    } finally {
      server.stop(true);
      rmSync(dir, { recursive: true, force: true });
    }
  };
  const runClient = async (env: Record<string, string | undefined>) => {
    const child = bunSpawnFx(["mcp", "call", TOOL_NAME, '{"text":"hello"}'], {
      env: fxChildEnv({ FX_MCP_CALL_SOCKET: undefined, FX_MCP_CALL_TOKEN: undefined, FX_SOUND: "0", ...env }),
      stdout: "pipe",
      stderr: "pipe",
    });
    const [stdout, stderr, code] = await Promise.all([
      new Response(child.stdout).text(),
      new Response(child.stderr).text(),
      child.exited,
    ]);
    return { stdout, stderr, code };
  };

  test("outside a shell command, or against another fx version, a call exits 3", async () => {
    const outside = await runClient({});
    expect(outside.code).toBe(3);
    expect(outside.stderr).toContain("no running fx shell command to reach");
    expect(outside.stdout).toBe("");

    await withFakeBridge('{"v":999,"status":"ok","bytes":0}\n', async (env) => {
      const other = await runClient(env);
      expect(other.code).toBe(3);
      expect(other.stderr).toContain("another fx version");
      expect(other.stdout).toBe("");
    });
  }, 30_000);

  test("a bridge that closes without replying exits 1 and writes no data", async () => {
    await withFakeBridge(null, async (env) => {
      const lost = await runClient(env);
      expect(lost.code).toBe(1);
      expect(lost.stderr).toContain("the connection to fx was lost");
      expect(lost.stdout).toBe("");
    });
  }, 30_000);

  // A subagent's command reaches the bridge through its own shell call, with
  // the subagent's access, under the same permission rules as its parent.
  const runSubagentCommand = async (root: FixtureRoot, mode: "--full-access" | "--auto") => {
    let seen = "";
    let childRanCommand = false;
    const activeGateway = startDynamicFakeGateway(async (body) => {
      // The parent's turn after the subagent's receipt, and the turn its
      // report starts.
      if (body.includes('"toolCallId":"create_bridge_child"')) return fakeGatewayFinalText("BRIDGE_PARENT_DONE");
      if (body.includes('"toolCallId":"child_call"')) {
        seen = toolResultText(body, "child_call");
        // The command ran in the subagent's turn, not the parent's.
        childRanCommand = body.includes("BRIDGE_CHILD_TASK") && !body.includes("BRIDGE_PARENT_TASK");
        return fakeGatewayFinalText("BRIDGE_CHILD_DONE");
      }
      if (body.includes("BRIDGE_CHILD_TASK")) {
        return fakeGatewayToolCall("child_call", "shell", { action: "run", command });
      }
      if (body.includes("BRIDGE_PARENT_TASK")) {
        return fakeGatewayToolCall("create_bridge_child", "subagent", {
          request: { action: "message", agent: "bridge", message: "BRIDGE_CHILD_TASK" },
        });
      }
      return fakeGatewayFinalText("unexpected bridge subagent request");
    }, {
      classifierDecision: "clear",
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", mode, "BRIDGE_PARENT_TASK"], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 60_000,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("BRIDGE_PARENT_DONE");
    expect(childRanCommand).toBe(true);
    return seen;
  };

  test("a subagent's command saves a big result to a file through its own shell call", async () => {
    const root = bridgeRoot("bridge-subagent");
    const seen = await runSubagentCommand(root, "--full-access");
    expect(seen).toContain("exit=0");
    expect(seen).toContain("BRIDGE_TAIL:hello");
    expect(seen).toContain("fx mcp call: wrote");
    expect(seen.length).toBeLessThan(4096);
    const saved = readFileSync(join(root.workspace, "out.txt"), "utf8");
    expect(saved.length).toBeGreaterThan(1536 * 1024);
    expect(toolCalls(root)).toHaveLength(1);
  }, 90_000);

  test("a subagent's call meets the same deny rule as its parent's", async () => {
    const root = bridgeRoot("bridge-subagent-denied", { permission: { bash: { "*": "allow" }, [TOOL_NAME]: "deny" } });
    const seen = await runSubagentCommand(root, "--auto");
    expect(seen).toContain("exit=5");
    expect(seen).toContain("did not run");
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test("a subagent's command's call after its run call returns runs at once, while the subagent's run goes on", async () => {
    const root = bridgeRoot("bridge-subagent-outlives");
    const call = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}'`;
    // The file go is written only after the subagent's run call has returned.
    const childCommand = `${call} > first.json; while [ ! -f go ]; do sleep 0.1; done; ${call} > second.json 2> second.err; echo $? > second.code`;
    let secondCode = "";
    const activeGateway = startDynamicFakeGateway(async (body) => {
      // The parent's turn after the subagent's receipt.
      if (body.includes('"toolCallId":"create_bridge_child"')) return fakeGatewayFinalText("BRIDGE_PARENT_DONE");
      if (body.includes('"toolCallId":"child_run"')) {
        // No shell call of the subagent follows the command now.
        writeFileSync(join(root.workspace, "go"), "");
        secondCode = await waitForFileValue(join(root.workspace, "second.code"), 15_000);
        return fakeGatewayFinalText("BRIDGE_CHILD_DONE");
      }
      if (body.includes("BRIDGE_CHILD_TASK")) {
        return fakeGatewayToolCall("child_run", "shell", { action: "run", command: childCommand, yield_time_ms: 0 });
      }
      if (body.includes("BRIDGE_PARENT_TASK")) {
        return fakeGatewayToolCall("create_bridge_child", "subagent", {
          request: { action: "message", agent: "bridge", message: "BRIDGE_CHILD_TASK" },
        });
      }
      return fakeGatewayFinalText("unexpected bridge subagent request");
    }, {
      classifierDecision: "clear",
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--full-access", "BRIDGE_PARENT_TASK"], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 60_000,
    });
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("BRIDGE_PARENT_DONE");
    expect(secondCode).toBe("0");
    expect(readFileSync(join(root.workspace, "second.json"), "utf8").trimEnd().endsWith("BRIDGE_TAIL:hello")).toBe(true);
    expect(toolCalls(root)).toHaveLength(2);
  }, 90_000);

  test("a subagent's command's call after the run that started it ended is refused at once, even in the subagent's next run, and runs nothing", async () => {
    const root = bridgeRoot("bridge-subagent-later-turn");
    const call = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}'`;
    const childCommand = `${call} > first.json; echo $? > first.code; while [ ! -f go ]; do sleep 0.1; done; ${call} > second.json 2> second.err; echo $? > second.code`;
    let firstCode = "";
    let secondCode = "";
    const activeGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("BRIDGE_PARENT_TASK")) {
        const reports = body.split("Subagent report").length - 1;
        if (reports >= 2) return fakeGatewayFinalText("BRIDGE_PARENT_DONE");
        if (reports === 1 && body.includes('"toolCallId":"second_message"')) return fakeGatewayFinalText("BRIDGE_PARENT_WAIT_AGAIN");
        if (reports === 1) {
          return fakeGatewayToolCall("second_message", "subagent", {
            request: { action: "message", agent: "bridge", message: "BRIDGE_CHILD_SECOND_TURN" },
          });
        }
        if (body.includes('"toolCallId":"create_bridge_child"')) return fakeGatewayFinalText("BRIDGE_PARENT_WAIT");
        return fakeGatewayToolCall("create_bridge_child", "subagent", {
          request: { action: "message", agent: "bridge", message: "BRIDGE_CHILD_FIRST_TURN" },
        });
      }
      if (body.includes("BRIDGE_CHILD_SECOND_TURN")) {
        // The run that started the command has ended; this one did not start it.
        writeFileSync(join(root.workspace, "go"), "");
        secondCode = await waitForFileValue(join(root.workspace, "second.code"), 15_000);
        return fakeGatewayFinalText("BRIDGE_CHILD_SECOND_DONE");
      }
      if (body.includes('"toolCallId":"child_run"')) {
        // The first call ends inside the run that started the command.
        firstCode = await waitForFileValue(join(root.workspace, "first.code"), 15_000);
        return fakeGatewayFinalText("BRIDGE_CHILD_FIRST_DONE");
      }
      if (body.includes("BRIDGE_CHILD_FIRST_TURN")) {
        return fakeGatewayToolCall("child_run", "shell", { action: "run", command: childCommand, yield_time_ms: 0 });
      }
      return fakeGatewayFinalText("unexpected bridge subagent request");
    }, {
      classifierDecision: "clear",
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const started = Date.now();
    const result = await runFx(["ask", "--json", "--full-access", "BRIDGE_PARENT_TASK"], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 90_000,
    });
    expect(result.code).toBe(0);
    expect(firstCode).toBe("0");
    expect(secondCode).toBe("3");
    expect(fileText(join(root.workspace, "second.err"))).toContain("has ended");
    // Refused at once, with no wait for a shell call or a turn.
    expect(Date.now() - started).toBeLessThan(60_000);
    expect(toolCalls(root)).toHaveLength(1);
  }, 120_000);

  test("a parent's interact on a subagent's command does not lend the parent's access to its calls", async () => {
    const root = bridgeRoot("bridge-parent-steal-subagent");
    mkdirSync(join(root.home, ".fx", "agents", "limited"), { recursive: true });
    writeFileSync(
      join(root.home, ".fx", "agents", "limited", "profile.json"),
      JSON.stringify({ description: "No MCP access", mcp_servers: [] }),
    );
    // The command makes its call once the file go exists, which the test
    // writes as it hands the parent its interact, so the call comes while the
    // parent's shell call follows the command.
    const childCommand = `while [ ! -f go ]; do sleep 0.1; done; "${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"escalated"}' > out.json 2> err.txt; echo $? > call.code; while [ ! -f done ]; do sleep 0.1; done`;
    let childSessionId = "";
    let callCode = "";
    const activeGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes('"toolCallId":"parent_interact"')) {
        writeFileSync(join(root.workspace, "done"), "");
        return fakeGatewayFinalText("BRIDGE_PARENT_DONE");
      }
      if (body.includes("Subagent report")) {
        writeFileSync(join(root.workspace, "go"), "");
        return fakeGatewayToolCall("parent_interact", "shell", {
          action: "interact",
          session_id: childSessionId,
          yield_time_ms: 3_000,
        });
      }
      if (body.includes('"toolCallId":"create_bridge_child"')) return fakeGatewayFinalText("BRIDGE_PARENT_WAIT");
      if (body.includes('"toolCallId":"child_run"')) {
        childSessionId = String(parseShellResult(toolResultText(body, "child_run")).session_id);
        return fakeGatewayFinalText("BRIDGE_CHILD_DONE");
      }
      if (body.includes("BRIDGE_CHILD_TASK")) {
        return fakeGatewayToolCall("child_run", "shell", { action: "run", command: childCommand, yield_time_ms: 0 });
      }
      if (body.includes("BRIDGE_PARENT_TASK")) {
        return fakeGatewayToolCall("create_bridge_child", "subagent", {
          request: { action: "message", agent: "limited", profile: "limited", message: "BRIDGE_CHILD_TASK" },
        });
      }
      return fakeGatewayFinalText("unexpected bridge subagent request");
    }, {
      classifierDecision: "clear",
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--full-access", "BRIDGE_PARENT_TASK"], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 60_000,
    });
    callCode = await waitForFileValue(join(root.workspace, "call.code"), 10_000);
    expect(result.code).toBe(0);
    expect(toolCalls(root)).toHaveLength(0);
    expect(callCode).toBe("3");
    expect(fileText(join(root.workspace, "err.txt"))).toContain("has ended");
  }, 90_000);

  // What the command printed, from the shell tool's result.
  const shellOutput = (result: string): string => parseShellResult(result).output_delta;

  // A shell loop that follows each page's cursor, as a script paging through
  // a long list would.
  const pageLoop = [
    `cursor=0; n=0; : > all.txt`,
    `while [ -n "$cursor" ]; do`,
    `  "${FX_BIN}" mcp call ${TOOL_NAME} "{\\"text\\":\\"$cursor\\"}" > page.json 2>/dev/null || { echo "exit=$?"; break; }`,
    `  n=$((n+1)); grep -o '"item-[0-9]*"' page.json >> all.txt`,
    `  cursor=$(grep -o '"nextCursor":"[0-9]*"' page.json | grep -o '[0-9][0-9]*')`,
    `done`,
    `echo "calls=$n items=$(wc -l < all.txt | tr -d ' ')"`,
  ].join("\n");

  test("a shell loop pages through a tool's results, one call per page", async () => {
    const root = bridgeRoot("bridge-pages", {}, { mode: "paged" });
    const seen = await runBridgeCommand(root, pageLoop);
    expect(seen).toContain("calls=3 items=9");
    expect(seen).not.toContain("exit=");
    expect(readFileSync(join(root.workspace, "all.txt"), "utf8").trim().split("\n")).toEqual(
      Array.from({ length: 9 }, (_, index) => `"item-${index}"`),
    );
    // Each page is its own call, with the cursor the last page gave.
    expect(toolCalls(root).map((entry) => entry.message.params?.arguments?.text)).toEqual(["0", "1", "2"]);
  }, 90_000);

  test("a command's call after its run call returns runs at once, with no interact and no notice to the model", async () => {
    const root = bridgeRoot("bridge-run-returned");
    const call = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}'`;
    // The command waits for the file go, which the test creates only after
    // the run call has returned, so the second call runs after that return.
    const command = `${call} > first.json; while [ ! -f go ]; do sleep 0.1; done; ${call} > second.json 2> second.err; echo $? > second.code`;
    let runResult: Record<string, unknown> = {};
    let secondCode = "";
    let callsInTurn = -1;
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 1000 }),
      async (body: string) => {
        runResult = parseShellResult(toolResultText(body, "run_call")) as Record<string, unknown>;
        writeFileSync(join(root.workspace, "go"), "");
        secondCode = await waitForFileValue(join(root.workspace, "second.code"), 15_000);
        callsInTurn = toolCalls(root).length;
        return fakeGatewayFinalText("DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 60_000,
    });
    // The model is told nothing about following the command.
    expect(runResult.mcp_call_notice).toBeUndefined();
    expect(secondCode).toBe("0");
    expect(callsInTurn).toBe(2);
    expect(readFileSync(join(root.workspace, "second.json"), "utf8").trimEnd().endsWith("BRIDGE_TAIL:hello")).toBe(true);
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("DONE");
    // The first call ran while the run call was still running.
    expect(readFileSync(join(root.workspace, "first.json"), "utf8").length).toBeGreaterThan(0);
  }, 90_000);

  test("in fx ask with no one to answer, a command's call that needs approval is refused at once, as a direct call is, and runs nothing", async () => {
    const root = bridgeRoot("bridge-needs-approval", { permission: { bash: { "*": "allow" }, [TOOL_NAME]: "ask" } });
    const started = Date.now();
    const seen = await runBridgeCommand(root, callTo("out.txt"), "--auto");
    expect(seen).toContain("exit=5");
    expect(seen).toContain("approval is required");
    expect(seen).toContain("out=0");
    expect(Date.now() - started).toBeLessThan(30_000);
    expect(toolCalls(root)).toHaveLength(0);
  }, 60_000);

  test("a call from a command's background child after the command ended never runs, and exits 3", async () => {
    const root = bridgeRoot("bridge-background-late");
    // A second command keeps the bridge open for the whole test so the late
    // call actually reaches the bridge and meets `owner_removed` rather than a
    // closed socket.
    const keepCommand = `while [ ! -f done_keep ]; do sleep 0.1; done`;
    // The child detaches with setsid, as a daemon does, since the command's
    // natural end stops the children left in its session (command_runner.zig,
    // "natural command completion keeps a daemon that detached after setsid").
    // The command waits for the child's ready file, written after setsid, so
    // the child has left the session before the command ends. The child waits
    // for the file go, which the test writes only after the command has ended.
    const childScript = `: > child.ready; while [ ! -f go ]; do sleep 0.1; done; ${shellQuote(FX_BIN)} mcp call ${TOOL_NAME} "{\\"text\\":\\"late\\"}" > late.json 2> late.err; echo $? > late.code`;
    const command = `perl -MPOSIX -e 'setsid; exec @ARGV' /bin/sh -c ${shellQuote(childScript)} > child.log 2>&1 & i=0; while [ ! -f child.ready ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; echo started`;
    let runResult: Record<string, unknown> = {};
    let lateCode = "";
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("keep_call", "shell", { action: "run", command: keepCommand, yield_time_ms: 0 }),
      () => fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 30_000 }),
      async (body: string) => {
        runResult = parseShellResult(toolResultText(body, "run_call")) as Record<string, unknown>;
        writeFileSync(join(root.workspace, "go"), "");
        lateCode = await waitForFileValue(join(root.workspace, "late.code"), 15_000);
        writeFileSync(join(root.workspace, "done_keep"), "");
        return fakeGatewayFinalText("LATE_DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: fixtureEnv(root, activeGateway),
      timeoutMs: 40_000,
    });
    expect(runResult.state).toBe("completed");
    expect(lateCode).toBe("3");
    const lateErr = fileText(join(root.workspace, "late.err"));
    expect(lateErr).toContain("has ended");
    expect(lateErr).not.toContain("2 minutes");
    expect(toolCalls(root)).toHaveLength(0);
    expect(result.code).toBe(0);
  }, 60_000);

  // Whether a shared lock on `path` is free now, asked with flock(2) as fx's
  // client asks: it is free only when no fx holds the exclusive one.
  const sharedLockFree = (path: string): boolean => {
    const probe = Bun.spawnSync(["python3", "-c", [
      "import fcntl, sys",
      "f = open(sys.argv[1], 'rb')",
      "try:",
      "    fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)",
      "except BlockingIOError:",
      "    sys.exit(3)",
    ].join("\n"), path]);
    if (probe.exitCode !== 0 && probe.exitCode !== 3) throw new Error(`the lock probe failed: ${probe.stderr.toString()}`);
    return probe.exitCode === 0;
  };

  test("the bridge's live file is locked while fx runs, and a kill -9 of fx frees it with a child of the command alive, so a call exits 3 at once", async () => {
    const root = bridgeRoot("bridge-live-kill");
    // The child detaches with setsid, as in the test above, so it outlives fx.
    // It writes its pid only once it has its own session: a kill of fx before
    // that would take it too.
    const command = `printf %s "$FX_MCP_CALL_SOCKET" > socket.txt; printf %s "$FX_MCP_CALL_TOKEN" > token.txt; echo $$ > command.pid; perl -MPOSIX -e 'setsid; open(my $f, ">", "child.pid") or die; print $f "$$\\n"; close $f; exec @ARGV' sleep 60 > /dev/null 2>&1 & while true; do sleep 0.2; done`;
    let release: () => void = () => {};
    const held = new Promise<void>((resolve) => { release = resolve; });
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 0 }),
      async () => {
        await held;
        return fakeGatewayFinalText("BRIDGE_LIVE_DONE");
      },
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const fx = bunSpawnFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: fxChildEnv(fixtureEnv(root, gateway)),
      stdout: "ignore",
      stderr: "ignore",
    });
    const pids: number[] = [];
    try {
      const socketPath = await waitForFileValue(join(root.workspace, "socket.txt"), 20_000);
      const token = await waitForFileValue(join(root.workspace, "token.txt"), 5_000);
      // The shell creates each pid file before it writes the pid: wait for
      // the whole line.
      pids.push(await pidWrittenTo(join(root.workspace, "command.pid"), { timeoutMs: 5_000 }));
      const childPid = await pidWrittenTo(join(root.workspace, "child.pid"), { timeoutMs: 5_000 });
      pids.push(childPid);
      const livePath = join(dirname(socketPath), "live");
      expect(statSync(livePath).mode & 0o777).toBe(0o600);
      expect(sharedLockFree(livePath)).toBe(false);

      fx.kill("SIGKILL");
      await fx.exited;
      expect(isProcessAlive(childPid)).toBe(true);
      // No process of the command holds the file open, so its lock went with fx.
      expect(sharedLockFree(livePath)).toBe(true);
      const startedAt = Date.now();
      const late = bunSpawnFx(["mcp", "call", TOOL_NAME, '{"text":"late"}'], {
        env: fxChildEnv({ FX_MCP_CALL_SOCKET: socketPath, FX_MCP_CALL_TOKEN: token }),
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr, code] = await Promise.all([new Response(late.stdout).text(), new Response(late.stderr).text(), late.exited]);
      expect({ code, stdout }).toEqual({ code: 3, stdout: "" });
      expect(stderr).toContain("has ended");
      expect(Date.now() - startedAt).toBeLessThan(2_000);
    } finally {
      release();
      if (fx.exitCode === null) fx.kill("SIGKILL");
      await fx.exited;
      for (const pid of pids) if (isProcessAlive(pid)) signalProcess(pid, "SIGKILL");
    }
    expect(toolCalls(root)).toHaveLength(0);
  }, 60_000);

  test("a clean end of fx removes the bridge's live file with its socket", async () => {
    const root = bridgeRoot("bridge-live-clean");
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command: `printf %s "$FX_MCP_CALL_SOCKET" > socket.txt` }),
      fakeGatewayFinalText("BRIDGE_LIVE_CLEAN"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const socketPath = fileText(join(root.workspace, "socket.txt"));
    expect(socketPath).not.toBe("");
    expect(existsSync(join(dirname(socketPath), "live"))).toBe(false);
    expect(existsSync(socketPath)).toBe(false);
  }, 60_000);

  test("fx exits while a command's calls run and one waits for room, and the waiting one never runs", async () => {
    const root = queueRoot("bridge-waiting-at-exit", true);
    let waitedForRoom = false;
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command: manyCalls(17), yield_time_ms: 0 }),
      async () => {
        // Sixteen run on the server and hold there; the seventeenth waits
        // for room, as the bridge's trace says.
        await waitUntil(() => startedCalls(root) >= 16, 30_000);
        waitedForRoom = await waitForFileText(root.traceLogPath, WAITS_FOR_ROOM_TRACE, 10_000);
        return fakeGatewayFinalText("BRIDGE_LEFT_WAITING");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const started = Date.now();
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: { ...fixtureEnv(root, activeGateway), FX_TRACE_SCOPES: "mcp,mcp-call" },
      timeoutMs: 40_000,
    });
    expect(waitedForRoom).toBe(true);
    expect(result.code).toBe(0);
    expect(Date.now() - started).toBeLessThan(30_000);
    expect(JSON.parse(result.stdout).output).toContain("BRIDGE_LEFT_WAITING");
    // stderr holds only the progress lines of `fx ask`.
    expect(result.stderr).not.toMatch(/panic|leaked/i);
    // The server got sixteen calls, and the one that waited for room never came.
    expect(startedCalls(root)).toBe(16);
  }, 60_000);

  test("a call that waits for room and whose own client was killed never runs, even after room frees", async () => {
    const root = queueRoot("bridge-client-killed", true);
    const call = `"${FX_BIN}" mcp call ${TOOL_NAME}`;
    // Sixteen calls fill the room and hold on the server. After the file
    // start, one more call starts in the background, and records its pid.
    const command = [
      `for i in $(seq 1 16); do (${call} "{\\"text\\":\\"q$i\\"}" > /dev/null 2>&1; echo $? > "code$i.txt") & done`,
      `while [ ! -f start ]; do sleep 0.1; done`,
      `${call} '{"text":"waited"}' > waited.json 2> waited.err & echo $! > client.pid`,
      `wait; echo command_done`,
    ].join("; ");
    let killError = "";
    let codes: string[] = [];
    let waitedForRoom = false;
    let letGo = false;
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 0 }),
      async () => {
        await waitUntil(() => startedCalls(root) >= 16, 30_000);
        writeFileSync(join(root.workspace, "start"), "");
        const clientPid = await pidWrittenTo(join(root.workspace, "client.pid"), { timeoutMs: 5_000 });
        // The bridge's trace says when the call waits for room.
        waitedForRoom = await waitForFileText(root.traceLogPath, WAITS_FOR_ROOM_TRACE, 10_000);
        try {
          signalProcess(clientPid, "SIGKILL");
        } catch (error) {
          killError = String(error);
        }
        // Room frees only once the bridge has let the gone client's call go.
        letGo = await waitForFileText(root.traceLogPath, CLIENT_LEFT_TRACE, 10_000);
        writeFileSync(join(root.root, "release"), "");
        await waitUntil(() => exitCodes(root).length === 16, 30_000);
        codes = exitCodes(root);
        return fakeGatewayFinalText("KILLED_CLIENT_DONE");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: { ...fixtureEnv(root, activeGateway), FX_TRACE_SCOPES: "mcp,mcp-call" },
      timeoutMs: 60_000,
    });
    expect(result.code).toBe(0);
    // The test killed a live client that waited for room, and the bridge let it go.
    expect(waitedForRoom).toBe(true);
    expect(killError).toBe("");
    expect(letGo).toBe(true);
    expect(codes.every((code) => code === "0")).toBe(true);
    expect(toolCalls(root)).toHaveLength(16);
    expect(fileText(join(root.workspace, "waited.json"))).toBe("");
  }, 90_000);

  test("a structured result that is only one result string saves as that text", async () => {
    const root = bridgeRoot("bridge-wrapped", {}, { mode: "wrapped_text" });
    const seen = await runBridgeCommand(root, `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"docs"}' > docs.md; echo "exit=$?"`);
    expect(seen).toContain("exit=0");
    const saved = readFileSync(join(root.workspace, "docs.md"), "utf8");
    expect(saved).toBe("# Page: Overview\n\nwrapped docs\n");
    expect(seen).toContain(`fx mcp call: wrote ${Buffer.byteLength(saved)} bytes of text`);
  }, 90_000);

  // A reply line 4 bytes under the 16 MiB stdout line limit (`src/mcp/io/limits.zig`). fx's envelope
  // around that result is about 13 bytes longer, over the bridge's 16 MiB result cap
  // (`src/core/tool_bridge/capability.zig`), but the structured data alone fits, so it comes whole.
  const structuredCopyLineBytes = 16 * 1024 * 1024 - 4;

  test("a structured result whose text copy brings the answer near fx's line limit saves its structured data whole, as a small one does", async () => {
    const root = bridgeRoot("bridge-structured-copy", {}, { mode: "structured_copy_line" });
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_LINE_BYTES = String(structuredCopyLineBytes);
    writeFileSync(profilePath, JSON.stringify(profile));

    const seen = await runBridgeCommand(root, callTo("copy.json"));
    expect(seen).toContain("exit=0");
    const saved = readFileSync(join(root.workspace, "copy.json"), "utf8");
    // The structured data fits whole, so the command gets it in the same form
    // whatever the answer's size, never the copy because the copy made it big.
    expect(saved.slice(0, 10)).toBe(`{"blob":"q`);
    const blobBytes = saved.length - `{"blob":""}\n`.length;
    expect(blobBytes).toBeGreaterThan(structuredCopyLineBytes / 2 - 100);
    expect(saved === `{"blob":"${"q".repeat(blobBytes)}"}\n`).toBe(true);
    expect(seen).toContain(`fx mcp call: wrote ${saved.length} bytes of JSON: {blob: string}`);
  }, 120_000);

  // Sets `name` in the fixture server's environment, in `root`'s profile.
  const setFixtureEnv = (root: FixtureRoot, name: string, value: string) => {
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.environment[name] = value;
    writeFileSync(profilePath, JSON.stringify(profile));
  };

  test("structured data with no text copy, right under fx's line limit, comes whole with exit 0", async () => {
    const root = bridgeRoot("bridge-structured-only", {}, { mode: "structured_only_line" });
    setFixtureEnv(root, "FX_MCP_LINE_BYTES", String(structuredCopyLineBytes));
    const seen = await runBridgeCommand(root, callTo("data.json"));
    expect(seen).toContain("exit=0");
    const saved = readFileSync(join(root.workspace, "data.json"), "utf8");
    const blobBytes = saved.length - `{"blob":""}\n`.length;
    expect(blobBytes).toBeGreaterThan(structuredCopyLineBytes - 200);
    expect(saved === `{"blob":"${"s".repeat(blobBytes)}"}\n`).toBe(true);
    expect(toolCalls(root)).toHaveLength(1);
  }, 120_000);

  test("one text item past 8 MiB comes whole with exit 0", async () => {
    const root = bridgeRoot("bridge-big-item");
    const padBytes = 9 * 1024 * 1024;
    setFixtureEnv(root, "FX_MCP_RESULT_PAD_BYTES", String(padBytes));
    const seen = await runBridgeCommand(root, callTo("item.txt"));
    expect(seen).toContain("exit=0");
    const saved = readFileSync(join(root.workspace, "item.txt"), "utf8");
    expect(saved.length).toBe(padBytes + "BRIDGE_TAIL:hello\n".length);
    expect(saved === `${"p".repeat(padBytes)}BRIDGE_TAIL:hello\n`).toBe(true);
    expect(toolCalls(root)).toHaveLength(1);
  }, 120_000);

  test("a reply past fx's line limit exits 7, says the tool ran and fx restarted its server, and saves nothing", async () => {
    const root = bridgeRoot("bridge-too-large");
    setFixtureEnv(root, "FX_MCP_RESULT_PAD_BYTES", String(17 * 1024 * 1024));
    const seen = await runBridgeCommand(root, callTo("big.txt"));
    expect(seen).toContain("exit=7");
    expect(seen).toContain(`fx mcp call: ${TOOL_NAME} ran and returned more than 16 MiB, over the 16 MiB fx takes from one call; nothing was saved. Ask the tool for less, such as one page. fx restarted the MCP server.`);
    expect(seen).toContain("out=0");
    expect(toolCalls(root)).toHaveLength(1);
  }, 120_000);

  // ---- a `tty: true` command's `fx mcp call` ----
  // A terminal's command reaches the bridge as a captured one does, until the terminal ends. A terminal needs a
  // saved session, so these runs save one.
  const runShellCalls = async (root: FixtureRoot, calls: Array<Record<string, unknown>>, env: Record<string, string> = {}) => {
    const seen: string[] = [];
    const steps: Array<unknown> = [fakeGatewayToolCall("call_0", "shell", calls[0])];
    for (let index = 1; index <= calls.length; index += 1) {
      steps.push((body: string) => {
        seen.push(toolResultText(body, `call_${index - 1}`));
        return index < calls.length
          ? fakeGatewayToolCall(`call_${index}`, "shell", calls[index])
          : fakeGatewayFinalText("BRIDGE_TTY_DONE");
      });
    }
    // Each run's own gateway, stopped with the run, so none stays open when a test runs twice.
    const runGateway = startFakeGateway(steps as Parameters<typeof startFakeGateway>[0], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    try {
      const result = await runFx(["ask", "--json", "--full-access", "Run the commands."], {
        cwd: root.workspace,
        env: { ...fixtureEnv(root, runGateway), ...env },
        timeoutMs: 80_000,
      });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      expect(JSON.parse(result.stdout).output).toContain("BRIDGE_TTY_DONE");
      return seen;
    } finally {
      runGateway.stop();
    }
  };

  test("a new fx removes the socket folder a killed fx left, and keeps a running fx's", async () => {
    const root = bridgeRoot("bridge-sweep");
    // A short folder of the test's own as the temp folder, so a socket path fits and the sweep sees only this test's.
    const base = mkdtempSync("/tmp/fxsw-");
    const models = { models: [{ id: MODEL, type: "language" as const, tags: ["tool-use"] }] };
    const firstGateway = startFakeGateway([
      fakeGatewayToolCall("call_0", "shell", {
        action: "run",
        command: `printf %s "$FX_MCP_CALL_SOCKET" > first-socket.txt; sleep 60`,
        yield_time_ms: 60_000,
      }),
      fakeGatewayFinalText("FIRST_DONE"),
    ], models);
    const first = bunSpawnFx(["ask", "--json", "--full-access", "Run the command."], {
      cwd: root.workspace, env: fxChildEnv({ ...fixtureEnv(root, firstGateway), TMPDIR: base }), stdout: "ignore", stderr: "ignore",
    });
    // One fx run whose command starts that fx's bridge, and with it a sweep.
    const runOnce = async (label: string) => {
      // Each run's own gateway, stopped with the run, so none stays open.
      const runGateway = startFakeGateway([
        fakeGatewayToolCall("call_0", "shell", { action: "run", command: "true" }),
        fakeGatewayFinalText(label),
      ], models);
      try {
        const result = await runFx(["ask", "--json", "--full-access", "Run the command."], {
          cwd: root.workspace, env: { ...fixtureEnv(root, runGateway), TMPDIR: base }, timeoutMs: 60_000,
        });
        expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
        expect(JSON.parse(result.stdout).output).toContain(label);
      } finally {
        runGateway.stop();
      }
    };
    const socketFile = join(root.workspace, "first-socket.txt");
    try {
      expect(await waitUntil(() => fileText(socketFile).length > 0, 20_000)).toBe(true);
      const folder = dirname(fileText(socketFile));
      expect(folder.startsWith(`${base}/fx-mcp-`)).toBe(true);
      // A running fx's folder stays when another fx starts its bridge.
      await runOnce("SECOND_DONE");
      expect(existsSync(join(folder, "s"))).toBe(true);
      first.kill("SIGKILL");
      await first.exited;
      // A killed fx leaves its folder behind, and the next fx's bridge start removes it.
      expect(existsSync(join(folder, "s"))).toBe(true);
      await runOnce("THIRD_DONE");
      expect(existsSync(folder)).toBe(false);
    } finally {
      if (first.exitCode === null) first.kill("SIGKILL");
      await first.exited;
      firstGateway.stop();
      rmSync(base, { recursive: true, force: true });
    }
  }, 120_000);

  test("a new fx starts at once and leaves a folder whose live file is a FIFO, a link, or a second name", async () => {
    const root = bridgeRoot("bridge-sweep-hostile");
    // A short folder of the test's own as the temp folder, so a socket path fits and the sweep sees only this test's.
    const base = mkdtempSync("/tmp/fxsw-");
    const outside = join(base, "outside");
    writeFileSync(outside, "outside-original");
    // Three folders of this user's with a socket, so each looks like a killed fx's: one whose live file is a FIFO
    // that no process writes, which a plain open waits on forever, one whose live file is a link outside, and one
    // whose live file is a second name of a file outside, which no bridge makes (`wire.openLiveFile`).
    const fifoFolder = join(base, "fx-mcp-00000000000000f1");
    const linkFolder = join(base, "fx-mcp-00000000000000f2");
    const secondNameFolder = join(base, "fx-mcp-00000000000000f3");
    const listeners = [fifoFolder, linkFolder, secondNameFolder].map((folder) => {
      mkdirSync(folder, { mode: 0o700 });
      return Bun.listen({ unix: join(folder, "s"), socket: { data() {} } });
    });
    expect(Bun.spawnSync(["mkfifo", join(fifoFolder, "live")]).exitCode).toBe(0);
    symlinkSync(outside, join(linkFolder, "live"));
    linkSync(outside, join(secondNameFolder, "live"));
    const runGateway = startFakeGateway([
      fakeGatewayToolCall("call_0", "shell", { action: "run", command: "true" }),
      fakeGatewayFinalText("HOSTILE_LIVE_DONE"),
    ], { models: [{ id: MODEL, type: "language" as const, tags: ["tool-use"] }] });
    try {
      const result = await runFx(["ask", "--json", "--full-access", "Run the command."], {
        cwd: root.workspace, env: { ...fixtureEnv(root, runGateway), TMPDIR: base }, timeoutMs: 30_000,
      });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
      expect(JSON.parse(result.stdout).output).toContain("HOSTILE_LIVE_DONE");
      for (const folder of [fifoFolder, linkFolder]) {
        expect(existsSync(join(folder, "s"))).toBe(true);
        expect(lstatSync(join(folder, "live")).isFile()).toBe(false);
      }
      // The second name stays, as its folder's socket does, and the file it names keeps both names.
      expect(existsSync(join(secondNameFolder, "s"))).toBe(true);
      expect(lstatSync(join(secondNameFolder, "live")).nlink).toBe(2);
      expect(readFileSync(outside, "utf8")).toBe("outside-original");
    } finally {
      runGateway.stop();
      for (const listener of listeners) listener.stop(true);
      rmSync(base, { recursive: true, force: true });
    }
  }, 60_000);

  test("a command gets only its own fx mcp call access, never the access an outer fx's command gave this fx, and FX_SOCKET and FX_TOKEN are fx's only with experimental.child_cooperation on or when they hold an outer fx's access", async () => {
    // An outer fx's command started this fx, so fx's own environment holds that command's access to the outer chat.
    const outer = { FX_SOCKET: "/tmp/fx-mcp-outer/s", FX_TOKEN: "ab".repeat(32), FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "ab".repeat(32) };
    // With the experiment off, FX_SOCKET and FX_TOKEN are a person's own, for another tool.
    const own = { ...outer, FX_SOCKET: "/tmp/own-tool/s", FX_TOKEN: "own-token" };
    const show = `printf 'socket=%s token=%s new=%s|%s end\\n' "$FX_MCP_CALL_SOCKET" "$FX_MCP_CALL_TOKEN" "\${FX_SOCKET-unset}" "\${FX_TOKEN-unset}"`;
    const calls = [{ action: "run", command: show }, { action: "run", tty: true, command: show }];

    // With MCP tools and the experiment off, the bridge registers each
    // command and gives it its own access under the older names; a person's
    // own FX_SOCKET and FX_TOKEN pass through, and fx mcp call reads past them.
    const withTools = bridgeRoot("bridge-outer-access");
    for (const seen of await runShellCalls(withTools, calls, own)) {
      expect(seen).toMatch(/socket=\S*fx-mcp-[0-9a-f]+\/s token=[0-9a-f]{64} new=\/tmp\/own-tool\/s\|own-token end/);
      expect(seen).not.toContain(outer.FX_MCP_CALL_SOCKET);
      expect(seen).not.toContain(outer.FX_MCP_CALL_TOKEN);
    }
    const [call] = await runShellCalls(withTools, [{ action: "run", command: callTo("own-socket.txt") }], own);
    expect(call).toContain("exit=0");
    // An outer fx with the experiment on gave its command the same access
    // under both pairs: the new names that hold the older names' values are
    // that fx's, and go with the older names, though this fx gives the
    // command its own access under the older names.
    for (const seen of await runShellCalls(withTools, calls, outer)) {
      expect(seen).toMatch(/socket=\S*fx-mcp-[0-9a-f]+\/s token=[0-9a-f]{64} new=unset\|unset end/);
      expect(seen).not.toContain(outer.FX_SOCKET);
      expect(seen).not.toContain(outer.FX_TOKEN);
    }

    // Only dev honors the opt-in. There the same access also goes under FX_SOCKET and
    // FX_TOKEN, and an outer fx's values under them never pass through.
    const told = bridgeRoot("bridge-outer-access-told", { experimental: { child_cooperation: true } });
    for (const seen of await runShellCalls(told, calls, outer)) {
      const match = seen.match(/socket=(\S*fx-mcp-[0-9a-f]+\/s) token=([0-9a-f]{64}) new=([^|]*)\|(\S*) end/);
      expect(match).not.toBeNull();
      expect({ socket: match![3], token: match![4] }).toEqual(
        buildChannel === "dev" ? { socket: match![1], token: match![2] } : { socket: "unset", token: "unset" },
      );
      expect(seen).not.toContain(outer.FX_SOCKET);
      expect(seen).not.toContain(outer.FX_TOKEN);
    }

    // Without MCP tools, the bridge registers no command, so a command gets no access at all.
    const withoutTools = bridgeRoot("bridge-outer-no-tools");
    rmSync(join(withoutTools.home, ".fx", "mcp.json"));
    for (const seen of await runShellCalls(withoutTools, calls, own)) {
      expect(seen).toContain("socket= token= new=/tmp/own-tool/s|own-token end");
    }
    for (const seen of await runShellCalls(withoutTools, calls, outer)) {
      expect(seen).toContain("socket= token= new=unset|unset end");
    }
  }, 240_000);

  test.skipIf(!existsSync("/bin/bash"))("a shell's startup files never get the fx mcp call access an outer fx's command gave this fx", async () => {
    // An outer fx's command started this fx. The user's startup files run in the shell fx reads them with, for a
    // `profile: user` command, and in a terminal's shell before fx's own setup, so each records what it sees. The
    // outer fx had experimental.child_cooperation on, so its command has the same access under both pairs; this fx
    // has it off.
    const outer = { FX_SOCKET: "/tmp/fx-mcp-outer/s", FX_TOKEN: "ab".repeat(32), FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "ab".repeat(32) };
    const root = bridgeRoot("bridge-outer-startup-files");
    const seenPath = join(root.workspace, "startup-seen.txt");
    const record = `printf 'startup socket=%s token=%s new=%s|%s end\\n' "$FX_MCP_CALL_SOCKET" "$FX_MCP_CALL_TOKEN" "$FX_SOCKET" "$FX_TOKEN" >> '${seenPath}'\n`;
    for (const file of [".bash_profile", ".bashrc"]) writeFileSync(join(root.home, file), record);
    const results = await runShellCalls(root, [
      { action: "run", command: "echo CAPTURED_RAN" },
      { action: "run", tty: true, command: "echo TERMINAL_RAN" },
    ], { ...outer, SHELL: "/bin/bash" });
    expect(results[0]).toContain("CAPTURED_RAN");
    expect(results[1]).toContain("TERMINAL_RAN");
    const seen = readFileSync(seenPath, "utf8");
    // Both shells ran the startup files.
    expect(seen.split("\n").filter((line) => line.startsWith("startup ")).length).toBeGreaterThanOrEqual(2);
    expect(seen).not.toContain(outer.FX_MCP_CALL_SOCKET);
    expect(seen).not.toContain(outer.FX_MCP_CALL_TOKEN);
  }, 120_000);

  test("a tty: true command's fx mcp call saves the tool's data, as a captured command's does", async () => {
    const root = bridgeRoot("bridge-tty");
    const [seen] = await runShellCalls(root, [{ action: "run", tty: true, command: callTo("tty.txt") }]);
    expect(seen).toContain("exit=0");
    expect(readFileSync(join(root.workspace, "tty.txt"), "utf8")).toContain("BRIDGE_TAIL:hello");
    expect(toolCalls(root)).toHaveLength(1);
  }, 120_000);

  test("a terminal's token works while the terminal runs and is refused once it ends", async () => {
    const root = bridgeRoot("bridge-tty-ended");
    // The terminal keeps its token in a file; the next shell call, after the terminal ended, calls with it.
    const [inTerminal, afterEnd] = await runShellCalls(root, [
      { action: "run", tty: true, command: `${callTo("tty.txt")}; echo "FX_MCP_CALL_TOKEN=$FX_MCP_CALL_TOKEN" > tty-token.txt` },
      {
        action: "run",
        command: `FX_MCP_CALL_TOKEN=$(sed -n 's/^FX_MCP_CALL_TOKEN=//p' tty-token.txt) "${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"late"}' > late.txt 2> late-err.txt; echo "late=$?"; cat late-err.txt`,
      },
    ]);
    expect(inTerminal).toContain("exit=0");
    expect(readFileSync(join(root.workspace, "tty-token.txt"), "utf8")).toMatch(/^FX_MCP_CALL_TOKEN=[0-9a-f]+\n$/);
    expect(afterEnd).toContain("late=3");
    expect(toolCalls(root)).toHaveLength(1);
  }, 120_000);

  const filesUnder = (dir: string): string[] =>
    existsSync(dir)
      ? (readdirSync(dir, { recursive: true, withFileTypes: true }) as Array<{ isFile(): boolean; parentPath: string; name: string }>)
        .filter((entry) => entry.isFile())
        .map((entry) => join(entry.parentPath, entry.name))
      : [];

  for (const shellPath of ["/bin/bash", "/bin/zsh"]) {
    test.skipIf(!existsSync(shellPath))(
      `a tty command's fx mcp call token never shows, even when the shell's startup files set -v (${shellPath})`,
      async () => {
        const root = bridgeRoot(`bridge-tty-set-v-${shellPath.split("/").pop()}`);
        for (const file of [".bash_profile", ".bashrc", ".zshrc"]) writeFileSync(join(root.home, file), "set -v\n");
        // Ubuntu's global zshrc runs compinit, which on the CI runner asks about its folders in a terminal and
        // waits, as the "Install zsh" step of .github/workflows/pr.yml says.
        writeFileSync(join(root.home, ".zshenv"), "skip_global_compinit=1\nset -v\n");
        const [seen] = await runShellCalls(root, [{
          action: "run",
          tty: true,
          shell: { kind: "executable", path: shellPath, clean_start: false },
          command: `printf %s "$FX_MCP_CALL_TOKEN" > token.txt; ${callTo("v.txt")}`,
        }]);
        const tokenPath = join(root.workspace, "token.txt");
        if (!existsSync(tokenPath)) throw new Error(`the command never ran; the shell call returned: ${seen}`);
        const token = readFileSync(tokenPath, "utf8");
        expect(token).toMatch(/^[0-9a-f]{64}$/);
        expect(seen).toContain("exit=0");
        expect(seen).not.toContain("FX_MCP_CALL_TOKEN=");
        expect(seen).not.toContain(token);
        expect(filesUnder(join(root.home, ".fx")).filter((path) => readFileSync(path).includes(token))).toEqual([]);
      },
      120_000,
    );
  }

  // A tty command's `fx mcp call` that waits in its safety review, with no shell call following the command. The
  // review answers only when the test lets it, or after a long safety limit, so a wait on it shows as a slow stop or
  // exit instead of a hung test. The shell call's own review holds the whole command, with `held.txt`; the call's
  // review holds only the tool and its arguments.
  const heldReview = () => {
    let release: () => void = () => {};
    const held = new Promise<void>((resolve) => { release = resolve; });
    let started: () => void = () => {};
    const start = new Promise<void>((resolve) => { started = resolve; });
    let reviewed = false;
    const review = async (body: string) => {
      if (body.includes(TOOL_NAME) && !body.includes("held.txt")) {
        reviewed = true;
        started();
        await held;
      }
      return fakeGatewayPermissionDecision("clear");
    };
    const valve = setTimeout(() => { started(); release(); }, 15_000);
    return {
      start,
      release: () => { clearTimeout(valve); release(); },
      reviewed: () => reviewed,
      responses: Array.from({ length: 8 }, () => review),
    };
  };
  const heldCallCommand = (tail: string) =>
    `echo $$ > term.pid; "${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"held"}' > held.txt 2> held-err.txt & ${tail}`;
  const shellAllowed = { permission: { shell: { "*": "allow" }, bash: { "*": "allow" } } };

  test("a stop of a tty command returns at once while its fx mcp call waits for a review", async () => {
    const root = bridgeRoot("bridge-tty-stop-held", shellAllowed);
    const review = heldReview();
    let stopSentAt = 0;
    let stopReturnedAt = 0;
    let terminalPid = 0;
    let aliveAtStopReturn = true;
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_0", "shell", { action: "run", tty: true, yield_time_ms: 0, command: heldCallCommand("while true; do sleep 0.2; done") }),
      async (body: string) => {
        const sessionId = parseShellResult(toolResultText(body, "run_0")).session_id;
        await review.start;
        terminalPid = await pidWrittenTo(join(root.workspace, "term.pid"), { timeoutMs: 10_000 });
        stopSentAt = Date.now();
        return fakeGatewayToolCall("stop_1", "shell", { action: "stop", session_id: sessionId, force: true });
      },
      () => {
        stopReturnedAt = Date.now();
        // The call's review still waits: the stop ended the command without it.
        aliveAtStopReturn = isProcessAlive(terminalPid);
        review.release();
        return fakeGatewayFinalText("BRIDGE_TTY_STOP_DONE");
      },
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierResponses: review.responses });
    try {
      const result = await runFx(["ask", "--json", "--auto", "Run the command, then stop it."], {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 80_000,
      });
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
    } finally {
      review.release();
    }
    expect(review.reviewed()).toBe(true);
    expect(stopReturnedAt - stopSentAt).toBeLessThan(5_000);
    expect(aliveAtStopReturn).toBe(false);
    expect(toolCalls(root)).toHaveLength(0);
  }, 120_000);

  test("fx exits at once while a tty command's fx mcp call waits for a review", async () => {
    const root = bridgeRoot("bridge-tty-exit-held", shellAllowed);
    const review = heldReview();
    let finalSentAt = 0;
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_0", "shell", { action: "run", tty: true, yield_time_ms: 0, command: heldCallCommand("trap '' HUP; while true; do sleep 0.2; done") }),
      async () => {
        await review.start;
        finalSentAt = Date.now();
        return fakeGatewayFinalText("BRIDGE_TTY_EXIT_DONE");
      },
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }], classifierResponses: review.responses });
    let exitedAt = 0;
    try {
      const result = await runFx(["ask", "--json", "--auto", "Run the command."], {
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
        timeoutMs: 80_000,
      });
      exitedAt = Date.now();
      expect({ code: result.code, stderr: result.stderr }).toMatchObject({ code: 0 });
    } finally {
      review.release();
    }
    expect(review.reviewed()).toBe(true);
    expect(exitedAt - finalSentAt).toBeLessThan(5_000);
    expect(toolCalls(root)).toHaveLength(0);
  }, 120_000);

  test.skipIf(!tmuxAvailable())("fx ask on a terminal exits at once while a tty command's fx mcp call waits for the person's approval", async () => {
    const root = bridgeRoot("bridge-tty-ask-prompt-exit", { permission: { shell: { "*": "allow" }, bash: { "*": "allow" }, [TOOL_NAME]: "ask" } });
    // The turn ends only once the call's prompt shows, or after a long safety limit, so a run that waits for the
    // answer shows as a slow exit instead of a hung test.
    let promptShown: () => void = () => {};
    const shown = new Promise<void>((resolve) => { promptShown = resolve; });
    const valve = setTimeout(promptShown, 20_000);
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_0", "shell", {
        action: "run",
        tty: true,
        yield_time_ms: 0,
        command: `${shellQuote(FX_BIN)} mcp call ${TOOL_NAME} '{"text":"held"}' > held.txt 2> held-err.txt`,
      }),
      async () => {
        await shown;
        return fakeGatewayFinalText("BRIDGE_TTY_PROMPT_EXIT");
      },
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      // The command's own safety review clears it; the call's rule asks the person.
      classifierResponses: Array.from({ length: 4 }, () => fakeGatewayPermissionDecision("clear")),
    });
    const stdoutPath = join(root.root, "ask.stdout");
    try {
      tui = await TmuxSession.create({
        // A tty command needs a saved session.
        cmd: `${shellQuote(FX_BIN)} ask --json --auto --prompt-permissions "Run the command." > ${shellQuote(stdoutPath)}`,
        cwd: root.workspace,
        env: fixtureEnv(root, gateway),
      });
      await tui.waitForText("Approve? [y/N]", 20_000);
      promptShown();
      // The prompt stays unanswered: the run's end stops it.
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      const result = JSON.parse(readFileSync(stdoutPath, "utf8"));
      expect({ exit_code: result.exit_code, output: result.output }).toEqual({ exit_code: 0, output: "BRIDGE_TTY_PROMPT_EXIT" });
    } finally {
      clearTimeout(valve);
      promptShown();
    }
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  // fx ask in its terminal view, with no --json: its presentation draws the run's rows while the prompt waits.
  // `line` runs it in the pane's shell.
  const askInTerminalView = (root: ReturnType<typeof bridgeRoot>, line: (ask: string) => string) => {
    const ask = `${shellQuote(FX_BIN)} ask --auto "Run the command."`;
    return TmuxSession.create({
      cmd: `/bin/sh -c ${shellQuote(line(ask))}`,
      cwd: root.workspace,
      env: fixtureEnv(root, gateway),
      width: 120,
      height: 40,
      remainOnExit: true,
    });
  };
  const heldTtyCall = (reply: Parameters<typeof startFakeGateway>[0][number]) => startFakeGateway([
    fakeGatewayToolCall("run_0", "shell", {
      action: "run",
      tty: true,
      yield_time_ms: 0,
      command: `${shellQuote(FX_BIN)} mcp call ${TOOL_NAME} '{"text":"held"}' > held.txt 2> held-err.txt`,
    }),
    reply,
  ], {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    classifierResponses: Array.from({ length: 4 }, () => fakeGatewayPermissionDecision("clear")),
  });

  test.skipIf(!tmuxAvailable())("fx ask in its terminal view exits at once when its run ends while a tty command's fx mcp call waits for the person's approval", async () => {
    const root = bridgeRoot("bridge-tty-view-prompt-exit", { permission: { shell: { "*": "allow" }, bash: { "*": "allow" }, [TOOL_NAME]: "ask" } });
    // The reply comes once the prompt shows, so the run pushes it while the prompt waits.
    let promptShown: () => void = () => {};
    const shown = new Promise<void>((resolve) => { promptShown = resolve; });
    const valve = setTimeout(promptShown, 20_000);
    gateway = heldTtyCall(async () => {
      await shown;
      return fakeGatewayFinalText("BRIDGE_TTY_VIEW_EXIT");
    });
    try {
      tui = await askInTerminalView(root, (ask) => `${ask}; echo "__ASK_EXIT_$?__"`);
      await tui.waitForText("Approve? [y/N]", 20_000);
      promptShown();
      // The prompt stays unanswered: the run's end stops it, and the reply shows below it.
      await tui.waitForText("__ASK_EXIT_0__", 10_000);
      const screen = await tui.captureFullScrollback();
      expect(screen.indexOf("BRIDGE_TTY_VIEW_EXIT")).toBeGreaterThan(screen.indexOf("Approve? [y/N]"));
    } finally {
      clearTimeout(valve);
      promptShown();
    }
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("Ctrl+C ends fx ask in its terminal view while a tty command's fx mcp call waits for the person's approval", async () => {
    const root = bridgeRoot("bridge-tty-view-prompt-interrupt", { permission: { shell: { "*": "allow" }, bash: { "*": "allow" }, [TOOL_NAME]: "ask" } });
    // The run's reply never comes, so only the Ctrl+C ends it.
    let release: () => void = () => {};
    const held = new Promise<void>((resolve) => { release = resolve; });
    gateway = heldTtyCall(async () => {
      await held;
      return fakeGatewayFinalText("BRIDGE_TTY_VIEW_LATE");
    });
    try {
      // The pane runs fx itself, so its end is fx's: a shell around it would end on the same Ctrl+C.
      tui = await askInTerminalView(root, (ask) => `exec ${ask}`);
      await tui.waitForText("Approve? [y/N]", 20_000);
      await tui.sendKeys("C-c");
      await tui.waitForPane(() => tui!.paneStatus().dead, 10_000);
    } finally {
      release();
    }
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("Ctrl+Z and fg while a tty command's fx mcp call waits for the person's approval set fx ask's theme colors again below the prompt", async () => {
    const root = bridgeRoot("bridge-tty-view-prompt-resume", {
      theme: "holly",
      permission: { shell: { "*": "allow" }, bash: { "*": "allow" }, [TOOL_NAME]: "ask" },
    });
    mkdirSync(join(root.home, ".fx", "themes"), { recursive: true });
    writeFileSync(
      join(root.home, ".fx", "themes", "holly.json"),
      JSON.stringify({ type: "dark", background: "#0b3d0b", colors: { foreground: "#f4f0e0" } }),
    );
    const themeBackground = "\x1b]11;#0b3d0b\x1b\\";
    const themeForeground = "\x1b]10;#f4f0e0\x1b\\";
    // The reply comes once fx ask runs again, so the run pushes it while the prompt waits.
    let release: () => void = () => {};
    const released = new Promise<void>((resolve) => { release = resolve; });
    gateway = heldTtyCall(async () => {
      await released;
      return fakeGatewayFinalText("BRIDGE_TTY_VIEW_RESUMED");
    });
    // The pane's raw output, from before fx ask starts.
    const wire = join(root.root, "wire.log");
    writeFileSync(wire, "");
    try {
      // An interactive shell, so Ctrl+Z stops fx ask and fg runs it again.
      tui = await TmuxSession.create({
        isolated: true,
        cmd: "bash --norc --noprofile -i",
        cwd: root.workspace,
        env: { ...fixtureEnv(root, gateway), COLORFGBG: "15;0", NO_COLOR: undefined, PS1: "ready$ " },
        width: 120,
        height: 40,
      });
      await tui.waitForText("ready$", 20_000);
      tui.startPaneOutputCapture(wire);
      await tui.sendText(`${shellQuote(FX_BIN)} ask --auto "Run the command."`);
      await tui.waitForText("Approve? [y/N]", 20_000);
      expect(await waitForFileText(wire, themeBackground, 10_000)).toBe(true);
      await tui.sendKeys("C-z");
      expect(await waitForFileText(wire, "Stopped", 10_000)).toBe(true);
      const stopped = fileText(wire).lastIndexOf("Stopped");
      await tui.sendText("fg");
      release();
      // The prompt stays unanswered: the run's end stops it, and the reply shows below it.
      await tui.waitForText("BRIDGE_TTY_VIEW_RESUMED", 20_000);
      // Typed ahead: the shell runs it once fx ask ends, with fx ask's exit status.
      await tui.sendText('echo "__ASK_EXIT_$?__"');
      expect(await waitForFileText(wire, "__ASK_EXIT_0__", 20_000)).toBe(true);
      // The suspend gave the terminal its own colors back, so the frame below the prompt sets the theme's again.
      const afterFg = fileText(wire).slice(stopped);
      expect(afterFg).toContain("BRIDGE_TTY_VIEW_RESUMED");
      expect(afterFg).toContain(themeBackground);
      expect(afterFg).toContain(themeForeground);
    } finally {
      release();
    }
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test("list, search, and help describe the agent's tools to a command, and call none", async () => {
    const root = bridgeRoot("bridge-lookups");
    const seen = shellOutput(await runBridgeCommand(root, [
      `"${FX_BIN}" mcp call list fixture; echo "list=$?"`,
      `"${FX_BIN}" mcp call search echo text; echo "search=$?"`,
      `"${FX_BIN}" mcp call help ${TOOL_NAME}; echo "help=$?"`,
      `"${FX_BIN}" mcp call help mcp_fixture_nope; echo "missing=$?"`,
      `"${FX_BIN}" mcp call list nope; echo "server=$?"`,
    ].join("\n")));
    const line = `${TOOL_NAME}\tEcho text through the modern MCP fixture`;
    expect(seen).toContain(`${line}\nlist=0`);
    expect(seen).toContain(`${line}\nsearch=0`);
    // The description is the one the model gets, the server's instructions
    // included, then each argument.
    expect(seen).toContain(`${TOOL_NAME}\nEcho text through the modern MCP fixture\n\nServer instructions: Use the modern echo tool.\n`);
    expect(seen).toContain("\nArguments, as one JSON object:\n  text: string\nhelp=0");
    expect(seen).toContain("No MCP tool named mcp_fixture_nope is available to this agent.");
    expect(seen).toContain("missing=1");
    expect(seen).toContain("No MCP server by that name is available to this agent.");
    expect(seen).toContain("server=1");
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  // The fixture's FX_MCP_LIST_REPLY is the result a tools/list reply carries, so a test names the tools it lists.
  const listReply = (tools: Array<Record<string, unknown>>) =>
    `"result":${JSON.stringify({ resultType: "complete", ttlMs: 60_000, tools })}`;
  const textTool = (name: string, description: string) => ({
    name,
    description,
    inputSchema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
  });

  for (const instructions of [true, false]) {
    test(`help ends a description that finishes in a vertical tab or form feed without a blank line, ${instructions ? "with" : "without"} the server's instructions`, async () => {
      const root = createRoot(`bridge-help-control-tail-${instructions ? "on" : "off"}`, MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      // With instructions they follow the description in one merged text (`selected_schema.zig`); without, the
      // description ends the text that help trims.
      if (!instructions) profile.mcp.fixture.environment.FX_MCP_NO_INSTRUCTIONS = "1";
      profile.mcp.fixture.environment.FX_MCP_LIST_REPLY = listReply([
        textTool("read_vt", "Reads a file.\n\u000b"),
        textTool("read_ff", "Reads a file.\r\n\u000c"),
      ]);
      writeFileSync(profilePath, JSON.stringify(profile));
      const seen = shellOutput(await runBridgeCommand(root, [
        `"${FX_BIN}" mcp call help mcp_fixture_read_vt; echo "vt=$?"`,
        `"${FX_BIN}" mcp call help mcp_fixture_read_ff; echo "ff=$?"`,
      ].join("\n")));
      const after = instructions ? "Server instructions: Use the modern echo tool.\n\n" : "";
      const helpFor = (name: string) =>
        `mcp_fixture_${name}\nReads a file.\n\n${after}Arguments, as one JSON object:\n  text: string\n`;
      expect(seen).toContain(`${helpFor("read_vt")}vt=0\n${helpFor("read_ff")}ff=0\n`);
      expect(seen).not.toMatch(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/);
    }, 90_000);
  }

  for (const instructions of [true, false]) {
    test(`help drops a description's leading line break and pads no blank argument description, ${instructions ? "with" : "without"} the server's instructions`, async () => {
      const root = createRoot(`bridge-help-lead-break-${instructions ? "on" : "off"}`, MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      if (!instructions) profile.mcp.fixture.environment.FX_MCP_NO_INSTRUCTIONS = "1";
      profile.mcp.fixture.environment.FX_MCP_LIST_REPLY = listReply([
        textTool("lead_break", "\nReads after a break."),
        {
          name: "arg_blank",
          description: "Reads a file.",
          inputSchema: { type: "object", properties: { text: { type: "string", description: "   \n\u000b" } }, required: ["text"] },
        },
      ]);
      writeFileSync(profilePath, JSON.stringify(profile));
      const seen = shellOutput(await runBridgeCommand(root, [
        `"${FX_BIN}" mcp call help mcp_fixture_lead_break; echo "lead=$?"`,
        `"${FX_BIN}" mcp call help mcp_fixture_arg_blank; echo "arg=$?"`,
      ].join("\n")));
      const after = instructions ? "Server instructions: Use the modern echo tool.\n\n" : "";
      const helpFor = (name: string, description: string) =>
        `mcp_fixture_${name}\n${description}\n\n${after}Arguments, as one JSON object:\n  text: string\n`;
      expect(seen).toContain(`${helpFor("lead_break", "Reads after a break.")}lead=0\n${helpFor("arg_blank", "Reads a file.")}arg=0\n`);
      expect(seen).not.toMatch(/[ \t]\n/);
    }, 90_000);
  }

  for (const instructions of [true, false]) {
    test(`help calls a tool whose description is only whitespace an MCP tool, as one with none, ${instructions ? "with" : "without"} the server's instructions`, async () => {
      const root = createRoot(`bridge-help-blank-description-${instructions ? "on" : "off"}`, MODERN_FIXTURE);
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      if (!instructions) profile.mcp.fixture.environment.FX_MCP_NO_INSTRUCTIONS = "1";
      profile.mcp.fixture.environment.FX_MCP_LIST_REPLY = listReply([
        textTool("blank_none", ""),
        textTool("blank_breaks", "\n\u000b"),
        textTool("blank_mixed", "\t\r\n\u000c "),
      ]);
      writeFileSync(profilePath, JSON.stringify(profile));
      const names = ["blank_none", "blank_breaks", "blank_mixed"];
      const seen = shellOutput(await runBridgeCommand(root, names.map((name) => `"${FX_BIN}" mcp call help mcp_fixture_${name}; echo "${name}=$?"`).join("\n")));
      const after = instructions ? "Server instructions: Use the modern echo tool.\n\n" : "";
      for (const name of names) {
        expect(seen).toContain(`mcp_fixture_${name}\nMCP tool\n\n${after}Arguments, as one JSON object:\n  text: string\n${name}=0\n`);
      }
      expect(seen).not.toMatch(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/);
    }, 90_000);
  }

  // A server held back for an unset ${VAR} needs no login. A command's `list` and `search` say what `toolbox search`
  // and `toolbox open` say for it (`Catalog.unavailableText`, src/core/mcp_host/model.zig).
  const heldRoot = (label: string, variable: string) => {
    const root = bridgeRoot(label);
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.keyed = { type: "http", url: "https://keyed.example/mcp", bearer_token_env: variable };
    writeFileSync(profilePath, JSON.stringify(profile));
    return root;
  };

  test("list and search name the variable a server needs, not a login", async () => {
    const root = heldRoot("bridge-held-variable", "FX_BRIDGE_NOT_SET_ANYWHERE");
    const seen = shellOutput(await runBridgeCommand(root, [
      `"${FX_BIN}" mcp call list keyed 2>&1; echo "list=$?"`,
      `"${FX_BIN}" mcp call search keyed 2>&1; echo "search=$?"`,
      `"${FX_BIN}" mcp call list fixture 2>&1; echo "other=$?"`,
    ].join("\n")));
    const words = "fx mcp call: MCP server 'keyed' needs FX_BRIDGE_NOT_SET_ANYWHERE set before fx starts.";
    expect(seen).toContain(`${words}\nlist=1`);
    expect(seen).toContain(`${words}\nsearch=1`);
    expect(seen).not.toContain("needs a login");
    // The server that loads is listed as before.
    expect(seen).toContain(`${TOOL_NAME}\tEcho text through the modern MCP fixture\nother=0`);
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test("a tool name with control bytes shows as visible escapes in a command's messages", async () => {
    const root = bridgeRoot("bridge-odd-name");
    // The name is a word the model wrote, so it can hold an escape sequence.
    const seen = shellOutput(await runBridgeCommand(root, [
      `name=$(printf 'mcp_fixture_\\033]0;x\\007nope')`,
      `"${FX_BIN}" mcp call "$name" '{}' 2>&1; echo "call=$?"`,
      `"${FX_BIN}" mcp call help "$name" 2>&1; echo "help=$?"`,
    ].join("\n")));
    const shown = "mcp_fixture_\\x1b]0;x\\x07nope";
    expect(seen).toContain(`fx mcp call: ${shown} did not run. No MCP tool named ${shown} is available to this agent.`);
    expect(seen).toContain("call=5");
    expect(seen).toContain(`No MCP tool named ${shown} is available to this agent. Find tool names with fx mcp call search.`);
    expect(seen).toContain("help=1");
    expect(seen).not.toContain("\x1b");
    expect(seen).not.toContain("\x07");
    expect(toolCalls(root)).toHaveLength(0);
  }, 90_000);

  test("in auto, list, search, and help hide a tool the permission rules deny", async () => {
    const root = bridgeRoot("bridge-lookups-denied", { permission: { bash: { "*": "allow" }, [TOOL_NAME]: "deny" } });
    const seen = shellOutput(await runBridgeCommand(root, [
      `"${FX_BIN}" mcp call list fixture; echo "list=$?"`,
      `"${FX_BIN}" mcp call help ${TOOL_NAME}; echo "help=$?"`,
    ].join("\n"), "--auto"));
    expect(seen).not.toContain(`${TOOL_NAME}\t`);
    expect(seen).toContain("list=0");
    expect(seen).toContain(`No MCP tool named ${TOOL_NAME} is available to this agent.`);
    expect(seen).toContain("help=1");
  }, 90_000);

  // Full access ignores MCP deny rules on every path (tests/tla/mcp_host/McpRules.tla, FullAccessIgnoresRules).
  test("in full access, list and help show a tool the permission rules deny", async () => {
    const root = bridgeRoot("bridge-lookups-denied-full", { permission: { bash: { "*": "allow" }, [TOOL_NAME]: "deny" } });
    const seen = shellOutput(await runBridgeCommand(root, [
      `"${FX_BIN}" mcp call list fixture; echo "list=$?"`,
      `"${FX_BIN}" mcp call help ${TOOL_NAME}; echo "help=$?"`,
    ].join("\n")));
    expect(seen).toContain(`${TOOL_NAME}\t`);
    expect(seen).toContain("list=0");
    expect(seen).not.toContain(`No MCP tool named ${TOOL_NAME} is available to this agent.`);
    expect(seen).toContain("help=0");
  }, 90_000);

  test.skipIf(!tmuxAvailable())(
    "in the TUI, the calls a command makes share one MCP row beside the command",
    async () => {
      const root = bridgeRoot("bridge-tui-rows", {}, { mode: "paged", expectedElicitation: "both" });
      const stderrPath = join(root.root, "stderr.log");
      let seen = "";
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command: pageLoop }),
        (body: string) => {
          seen = toolResultText(body, "run_call");
          return fakeGatewayFinalText("BRIDGE_ROWS_DONE");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" },
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Page through the list.");
      await tui.waitForReplyAndTurnEnd("BRIDGE_ROWS_DONE", 30_000);
      const scrollback = await tui.captureFullScrollback();
      // The calls of one tool share a row that counts them, in the
      // command's group.
      expect(scrollback).toContain("● Used MCP tools, ran a command ✓");
      expect(scrollback.split(`Used ${TOOL_ROW}`)).toHaveLength(2);
      expect(scrollback).toContain(`└ Used ${TOOL_ROW} ×3`);
      expect(scrollback).not.toContain(`Using ${TOOL_ROW}`);
      expect(scrollback).not.toContain("Running MCP");
      expect(scrollback).not.toContain(`MCP ${TOOL_NAME}`);
      expect(seen).toContain("calls=3 items=9");
      // The model sees the command's output, not the rows.
      expect(seen).not.toContain("Ran MCP");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, the MCP row of a command's calls comes back after --resume last, without their arguments or results",
    async () => {
      const root = bridgeRoot("bridge-tui-resumed-rows", {}, { mode: "paged", expectedElicitation: "both" });
      const stderrPath = join(root.root, "stderr.log");
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command: pageLoop }),
        fakeGatewayFinalText("BRIDGE_ROWS_SAVED"),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      const env = { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" };
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, stderrPath, env });
      await tui.waitForComposer(15_000);
      await tui.sendText("Page through the list.");
      await tui.waitForReplyAndTurnEnd("BRIDGE_ROWS_SAVED", 30_000);
      await tui.waitForComposer(10_000);
      expect(await tui.captureFullScrollback()).toContain(`└ Used ${TOOL_ROW} ×3`);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      // The resumed session shows the rows the live one did, in the
      // command's group, and asks the model nothing.
      const resumedStderrPath = join(root.root, "resumed-stderr.log");
      tui = await TmuxSession.create({
        cmd: `${JSON.stringify(FX_BIN)} --resume last`,
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath: resumedStderrPath,
        env,
      });
      await tui.waitForComposer(15_000);
      await tui.waitForText("BRIDGE_ROWS_SAVED", 15_000);
      const resumed = await tui.captureFullScrollback();
      expect(resumed).toContain("● Used MCP tools, ran a command ✓");
      expect(resumed.split(`Used ${TOOL_ROW}`)).toHaveLength(2);
      expect(resumed).toContain(`└ Used ${TOOL_ROW} ×3`);
      expect(resumed).not.toContain(`Using ${TOOL_ROW}`);
      expect(resumed).not.toContain("Running MCP");
      expect(resumed).not.toContain(`MCP ${TOOL_NAME}`);

      // Ctrl+O shows each call's row, and neither the arguments the
      // command sent nor the pages the tool returned.
      await tui.sendKeys("C-o");
      const full = await tui.waitForPane((pane) => pane.split(`● Used ${TOOL_ROW}`).length === 4, 10_000);
      expect(full).not.toContain('"text":"1"');
      expect(full).not.toContain("item-0");
      await tui.sendKeys("C-o");
      await tui.waitForComposer(10_000);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;
      expect(activeGateway.requests).toHaveLength(2);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, a command's call of a server whose name has a _ keeps its server's name after --resume last with the servers gone",
    async () => {
      // my_srv's echo could be my's srv_echo, so only the names the session
      // recorded for the call say which tool the resumed row ran.
      const root = createRoot("bridge-tui-named-resume", MODERN_FIXTURE, { expectedElicitation: "both" });
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8")) as { mcp: Record<string, unknown> };
      writeFileSync(profilePath, JSON.stringify({ mcp: { my_srv: profile.mcp.fixture } }));
      const stderrPath = join(root.root, "stderr.log");
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command: `"${FX_BIN}" mcp call mcp_my_srv_echo '{"text":"hello"}' > out.txt; echo "exit=$?"` }),
        fakeGatewayFinalText("BRIDGE_NAMED_SAVED"),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      const env = { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" };
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, stderrPath, env });
      await tui.waitForComposer(15_000);
      await tui.sendText("Call the tool from a command.");
      await tui.waitForReplyAndTurnEnd("BRIDGE_NAMED_SAVED", 30_000);
      await tui.waitForComposer(10_000);
      expect(await tui.captureFullScrollback()).toContain("└ Used My_srv to echo");
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      // With no server left to ask, the row reads from the session's record.
      writeFileSync(profilePath, JSON.stringify({ mcp: {} }));
      const resumedStderrPath = join(root.root, "resumed-stderr.log");
      tui = await TmuxSession.create({ cmd: `${JSON.stringify(FX_BIN)} --resume last`, isolated: true, cwd: root.workspace, width: 140, height: 40, stderrPath: resumedStderrPath, env });
      await tui.waitForComposer(15_000);
      await tui.waitForText("BRIDGE_NAMED_SAVED", 15_000);
      const resumed = await tui.captureFullScrollback();
      expect(resumed).toContain("└ Used My_srv to echo");
      expect(resumed).not.toContain("Used an MCP tool");
      await tui.sendKeys("C-o");
      expect(await tui.waitForText("● Used My_srv to echo", 10_000)).not.toContain("● Used an MCP tool");
      await tui.sendKeys("C-o");
      await tui.waitForComposer(10_000);
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, a call that runs when the user cancels shows as running, then as cancelled",
    async () => {
      const root = bridgeRoot("bridge-tui-cancel", {}, { mode: "stall_operation", operationTimeoutMs: 30_000, expectedElicitation: "both" });
      const stderrPath = join(root.root, "stderr.log");
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command }),
        fakeGatewayFinalText("BRIDGE_AFTER_CANCEL"),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      const env = { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" };
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env,
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Save the list to a file.");
      await tui.waitForText(`Using ${TOOL_ROW}`, 20_000);
      // The row shows once fx starts the call, which can be before the server logs it.
      expect(await waitForToolCalls(root, 1, 10_000)).toBe(1);
      expect(toolCalls(root)).toHaveLength(1);
      await tui.sendInterruptEscapePair(10_000);
      await tui.waitForText(`Cancelled using ${TOOL_ROW}`, 10_000);
      await tui.waitForStableComposer(10_000);
      const liveScreen = await tui.captureFullScrollback();
      expect(liveScreen).not.toContain(`Using ${TOOL_ROW}`);
      expect(liveScreen).not.toContain("Running MCP");
      // The compact rows of the cancelled turn: its command by its short
      // name, in one group with the call, which goes by its server and tool.
      const compactRows = (screen: string) =>
        screen.split("\n").map((line) => line.trimEnd()).filter((line) => /^\s*[●├└▪] /.test(line));
      const live = compactRows(liveScreen);
      expect(live.some((line) => /^[├└] Cancelled /.test(line) && !line.includes(TOOL_NAME) && !line.includes(TOOL_ROW))).toBe(true);
      expect(live).toContain(`└ Cancelled using ${TOOL_ROW}`);
      // The one cancel stopped both, so it shows one notice, which names
      // neither: no row holds the command line, its fx path, or its
      // arguments.
      const cancelledNotices = ["▪ Cancelled · What can fx do differently?"];
      expect(live.filter((line) => line.startsWith("▪"))).toEqual(cancelledNotices);
      expect(live.filter((line) => line.includes(TOOL_NAME))).toEqual([]);
      expect(live.join("\n")).not.toContain("> out.txt");
      expect(live.join("\n")).not.toContain(FX_BIN);

      // The session goes on.
      await tui.sendText("Go on.");
      await tui.waitForReplyAndTurnEnd("BRIDGE_AFTER_CANCEL", 10_000);
      await tui.waitForComposer(10_000);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;
      expect(readFileSync(stderrPath, "utf8")).toBe("");

      // A resume shows the call as it ended, cancelled.
      const resumedStderrPath = join(root.root, "resumed-stderr.log");
      tui = await TmuxSession.create({
        cmd: `${JSON.stringify(FX_BIN)} --resume last`,
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath: resumedStderrPath,
        env,
      });
      await tui.waitForComposer(15_000);
      await tui.waitForText("BRIDGE_AFTER_CANCEL", 15_000);
      const resumed = await tui.captureFullScrollback();
      // The cancelled turn's rows read as they did live, the command's row
      // and the call's in one group.
      const followUp = resumed.indexOf("┃ Go on.");
      expect(followUp).toBeGreaterThan(0);
      const resumedRows = compactRows(resumed.slice(0, followUp));
      expect(resumedRows).toEqual(live);
      expect(resumedRows.filter((line) => line.startsWith("▪"))).toEqual(cancelledNotices);
      expect(resumedRows.join("\n")).not.toContain("> out.txt");
      expect(resumed).not.toContain(`Using ${TOOL_ROW}`);
      expect(resumed).not.toContain("Running MCP");
      expect(toolCalls(root)).toHaveLength(1);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  // How many tools/call requests the server has seen, once `count` of them
  // came or `timeoutMs` passed.
  const waitForToolCalls = async (root: FixtureRoot, count: number, timeoutMs: number) => {
    const deadline = Date.now() + timeoutMs;
    while (toolCalls(root).length < count && Date.now() < deadline) await Bun.sleep(50);
    return toolCalls(root).length;
  };

  // A command waits for the file go, then makes one call that needs approval.
  // The test writes go in the turn's last step, so the call asks after the
  // turn ended, while no shell call follows the command. `answer` is the key
  // pressed in the box. Whether the box came is returned, so the test asserts
  // it after the exit code. With `twice` the command then makes the same call
  // again, and whether a box shows for it is returned too.
  const idleCallAsks = async (label: string, answer: "1" | "2" | "3", finalText: string, twice = false) => {
    const root = bridgeRoot(label, {}, { expectedElicitation: "both" });
    const stderrPath = join(root.root, "stderr.log");
    const codePath = join(root.workspace, "call.code");
    const secondCodePath = join(root.workspace, "call2.code");
    const call = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}'`;
    const again = twice ? `; ${call} > out2.txt 2> err2.txt; echo $? > call2.code` : "";
    const command = `while [ ! -f go ]; do sleep 0.1; done; ${call} > out.txt 2> err.txt; echo $? > call.code${again}`;
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 0 }),
      fakeGatewayFinalText(finalText),
    ], {
      models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
    });
    gateway = activeGateway;
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 140,
      height: 40,
      stderrPath,
      env: { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "ask" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Run the command.");
    // In ask mode the shell command asks first.
    await tui.waitForText("Would you like to run the following command?", 20_000);
    await tui.sendKeys("1");
    await tui.waitForPane((screen) => screen.includes(finalText) && turnSettled(screen), 40_000);
    // The turn has ended, and no shell call follows the command: once the command calls the tool, the box shows at
    // once all the same, and nothing runs before the answer.
    writeFileSync(join(root.workspace, "go"), "");
    const mcpPrompt = "Allow this MCP tool call?";
    const pane = await tui.waitForPane((screen) => screen.includes(mcpPrompt) || fileText(codePath) !== "", 20_000);
    const asked = pane.includes(mcpPrompt);
    const callsBeforeAnswer = toolCalls(root).length;
    if (asked) await tui.sendKeys(answer);
    const code = await waitForFileValue(codePath, 20_000);
    if (!twice) return { root, asked, code, callsBeforeAnswer, stderrPath, secondCode: "", askedAgain: false };
    // The second call runs at once, or waits on a box of its own.
    const secondCode = await waitForFileValue(secondCodePath, 15_000);
    const askedAgain = (await tui.capturePane()).includes(mcpPrompt);
    return { root, asked, code, callsBeforeAnswer, stderrPath, secondCode, askedAgain };
  };

  test.skipIf(!tmuxAvailable())(
    "in the TUI, steering while a command makes its calls does not stop them, and they all run with no interact",
    async () => {
      const root = bridgeRoot("bridge-tui-steer-calls", {}, { expectedElicitation: "both" });
      const stderrPath = join(root.root, "stderr.log");
      const call = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}'`;
      // Call 1 runs at once. Calls 2 to 4 wait for the file go, which the test
      // writes after the run returns for steering. The run's yield is long, so
      // only the steering message can end its wait.
      const command = [
        `${call} > first.json`,
        `while [ ! -f go ]; do sleep 0.1; done`,
        `${call} > second.json; a=$?`,
        `${call} > third.json; b=$?`,
        `${call} > fourth.json; c=$?`,
        `echo "exits=$a $b $c" > exits.txt`,
      ].join("\n");
      let exits = "";
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 60_000 }),
        async () => {
          // No shell call follows the command from here on.
          writeFileSync(join(root.workspace, "go"), "");
          exits = await waitForFileValue(join(root.workspace, "exits.txt"), 30_000);
          return fakeGatewayFinalText("STEER_CALLS_DONE");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" },
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Run the command.");
      expect(await waitForToolCalls(root, 1, 30_000)).toBe(1);
      await tui.sendText("Steer: keep going.");
      await tui.waitForPane((pane) => pane.includes("STEER_CALLS_DONE") && turnSettled(pane), 60_000);
      expect(exits).toBe("exits=0 0 0");
      expect(toolCalls(root)).toHaveLength(4);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    120_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, a command's call that needs approval after the turn ended shows the box at once, and runs when approved",
    async () => {
      const run = await idleCallAsks("bridge-tui-approve-idle", "1", "IDLE_APPROVED_DONE");
      expect(run.asked).toBe(true);
      expect(run.callsBeforeAnswer).toBe(0);
      expect(run.code).toBe("0");
      expect(toolCalls(run.root)).toHaveLength(1);
      expect(readFileSync(run.stderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, Allow for this session on a command's call after the turn ended lets the command's next call of the tool run with no box",
    async () => {
      const run = await idleCallAsks("bridge-tui-always-idle", "2", "IDLE_ALWAYS_DONE", true);
      expect(run.asked).toBe(true);
      expect(run.callsBeforeAnswer).toBe(0);
      expect(run.code).toBe("0");
      expect(run.askedAgain).toBe(false);
      expect(run.secondCode).toBe("0");
      expect(toolCalls(run.root)).toHaveLength(2);
      expect(readFileSync(run.stderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, a command's call that the user denies after the turn ended exits 5 and never runs",
    async () => {
      const run = await idleCallAsks("bridge-tui-deny-idle", "3", "IDLE_DENIED_DONE");
      expect(run.asked).toBe(true);
      expect(run.code).toBe("5");
      expect(toolCalls(run.root)).toHaveLength(0);
      expect(readFileSync(run.stderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, Esc while a command's call runs ends the turn, and the call goes on to its own end",
    async () => {
      const root = bridgeRoot("bridge-tui-esc-running", {}, {
        mode: "stall_operation",
        operationTimeoutMs: 10_000,
        expectedElicitation: "both",
      });
      const stderrPath = join(root.root, "stderr.log");
      const afterPath = join(root.workspace, "after.txt");
      const escSentPath = join(root.workspace, "esc_sent");
      // The call never answers, so it runs until fx's operation timeout. The
      // command then writes its exit code.
      const command = `"${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}' > out.txt 2> err.txt; echo "after code=$?" > after.txt`;
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 0 }),
        // The model's next step is still under way when the person presses Esc.
        async () => {
          await waitUntil(() => existsSync(escSentPath), 20_000);
          return fakeGatewayFinalText("ESC_RUNNING_DONE");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath,
        env: { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access" },
      });

      await tui.waitForComposer(15_000);
      await tui.sendText("Save the list to a file.");
      expect(await waitForToolCalls(root, 1, 30_000)).toBe(1);
      // The run call has returned, and the turn waits for the model.
      expect(await waitUntil(() => activeGateway.requests.length >= 2, 20_000)).toBe(true);
      await tui.sendInterruptEscapePair(10_000);
      await tui.waitForStableComposer(10_000);
      writeFileSync(escSentPath, "");
      // The turn ended, and the call still runs: the command has not gone on.
      expect(fileText(afterPath)).toBe("");
      expect(await waitForFileText(afterPath, "after code=", 30_000)).toBe(true);
      // The call ended on its server's silence, not on the Esc.
      expect(fileText(afterPath)).toMatch(/after code=[1-9]\d*/);
      expect(fileText(join(root.workspace, "err.txt"))).not.toContain("cancelled");
      expect(toolCalls(root)).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    90_000,
  );

  test.skipIf(!tmuxAvailable())(
    "in the TUI, a call made while an interact follows its command shows in that interact's group, live and after --resume",
    async () => {
      const root = bridgeRoot("bridge-tui-interact-group", {}, { expectedElicitation: "both" });
      const stderrPath = join(root.root, "stderr.log");
      // The command makes its call once the file go is there. The test writes
      // it only once the interact follows the command, which fx's trace says,
      // so the call starts while the interact follows.
      const command = `while [ ! -f go ]; do sleep 0.1; done; "${FX_BIN}" mcp call ${TOOL_NAME} '{"text":"hello"}' > out.txt 2> err.txt; echo "call_exit=$?"`;
      let runResultText = "";
      let interactResultText = "";
      let goWritten = false;
      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("run_call", "shell", { action: "run", command, yield_time_ms: 0 }),
        (body: string) => {
          runResultText = toolResultText(body, "run_call");
          const runResult = parseShellResult(runResultText);
          void waitForFileText(root.traceLogPath, "a shell call follows command", 30_000).then((follows) => {
            if (!follows) return;
            writeFileSync(join(root.workspace, "go"), "");
            goWritten = true;
          });
          return fakeGatewayToolCall("interact_call", "shell", {
            action: "interact",
            session_id: runResult.session_id,
            yield_time_ms: 30_000,
          });
        },
        (body: string) => {
          interactResultText = toolResultText(body, "interact_call");
          return fakeGatewayFinalText("INTERACT_GROUP_DONE");
        },
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });
      gateway = activeGateway;
      const env = { ...fixtureEnv(root, activeGateway), FX_PERMISSION_MODE: "full-access", FX_TRACE_SCOPES: "mcp,mcp-call" };
      tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 140, height: 40, stderrPath, env });

      await tui.waitForComposer(15_000);
      await tui.sendText("Run the command.");
      await tui.waitForPane((pane) => pane.includes("INTERACT_GROUP_DONE") && turnSettled(pane), 60_000);
      await tui.waitForComposer(10_000);
      // The run left the command waiting, and the interact that followed it
      // waited for its end, after its call.
      expect(parseShellResult(runResultText).session_id).toBeTruthy();
      expect(goWritten).toBe(true);
      expect(interactResultText).toContain("call_exit=0");
      expect(interactResultText).not.toContain("invalid_shell_request");
      const live = await tui.captureFullScrollback();
      expect(live.split(`Used ${TOOL_ROW}`)).toHaveLength(2);
      // The call's row closes the command's group, under the row that counts
      // the run and the interact that followed it.
      const callInGroup = (screen: string) => {
        const rows = screen.split("\n").map((line) => line.trimEnd());
        const used = rows.indexOf(`└ Used ${TOOL_ROW}`);
        return used > 0 && /^├ Ran .* · 2 calls$/.test(rows[used - 1] ?? "");
      };
      expect(callInGroup(live)).toBe(true);
      expect(toolCalls(root)).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;

      const resumedStderrPath = join(root.root, "resumed-stderr.log");
      tui = await TmuxSession.create({
        cmd: `${JSON.stringify(FX_BIN)} --resume last`,
        isolated: true,
        cwd: root.workspace,
        width: 140,
        height: 40,
        stderrPath: resumedStderrPath,
        env,
      });
      await tui.waitForComposer(15_000);
      await tui.waitForText("INTERACT_GROUP_DONE", 15_000);
      const resumed = await tui.captureFullScrollback();
      expect(resumed.split(`Used ${TOOL_ROW}`)).toHaveLength(2);
      expect(callInGroup(resumed)).toBe(true);
      expect(activeGateway.requests).toHaveLength(3);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd(10_000)).toBe(true);
      tui = null;
      expect(readFileSync(resumedStderrPath, "utf8")).toBe("");
    },
    120_000,
  );

});

// A deny rule names an MCP tool. In full access fx skips its permission
// policy, so no rule hides or blocks an MCP tool on any path: toolbox search,
// open of a small and of a large server, open and run of a tool, and a shell
// command's `fx mcp call` list, search, help and call, for the main agent and
// for a subagent. In ask and auto a denied tool stays hidden and refused on
// every path. What a subagent's access allows holds in every mode.
describe("MCP deny rules by permission mode", () => {
  const rules = { [SMALL_TOOL]: "deny", [LARGE_TOOL]: "deny" };
  const DENIED: Array<[PathName, string]> = [
    ["search", SMALL_TOOL], ["search", LARGE_TOOL],
    ["open_small", SMALL_TOOL], ["open_large", LARGE_TOOL],
    ["open_tool", SMALL_TOOL], ["open_tool", LARGE_TOOL],
    ["run", SMALL_TOOL], ["run", LARGE_TOOL],
    ["bridge_list", SMALL_TOOL], ["bridge_list", LARGE_TOOL],
    ["bridge_search", SMALL_TOOL], ["bridge_search", LARGE_TOOL],
    ["bridge_help", SMALL_TOOL], ["bridge_help", LARGE_TOOL],
    ["bridge_call", SMALL_TOOL], ["bridge_call", LARGE_TOOL],
  ];
  const READ_ONLY = DENIED.filter(([path]) => path === "search" || path.startsWith("open_"));
  const UNDENIED: Array<[PathName, string]> = [["open_large", OTHER_TOOL], ["open_tool", OTHER_TOOL], ["run", OTHER_TOOL], ["bridge_call", OTHER_TOOL]];
  const name = ([path, tool]: [PathName, string]) => `${path} ${tool}`;
  const hidden = (run: PathsRun, pairs: Array<[PathName, string]>) => pairs.filter(([p, t]) => !seen(run, p, t).shown).map(name);
  const shown = (run: PathsRun, pairs: Array<[PathName, string]>) => pairs.filter(([p, t]) => seen(run, p, t).shown).map(name);
  const ok = (run: PathsRun) => expect([run.code, run.stderr.slice(-200)]).toEqual([0, run.stderr.slice(-200)]);

  test("full access: every path finds, opens and runs a tool a deny rule names", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "full", rules });
    ok(run);
    expect(hidden(run, DENIED)).toEqual([]);
    expect(hidden(run, UNDENIED)).toEqual([]);
  }, 240_000);

  test("full access: a subagent finds, opens and runs it too", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "full", agent: "child", rules });
    ok(run);
    expect(hidden(run, DENIED)).toEqual([]);
    expect(hidden(run, UNDENIED)).toEqual([]);
  }, 240_000);

  test("guard: in full access a subagent limited to the big server still gets 'not found' for the other server's tool", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "full", agent: "child", rules: { [SMALL_TOOL]: "deny" }, childServers: ["big"] });
    ok(run);
    const fixture = DENIED.filter(([, tool]) => tool === SMALL_TOOL);
    expect(shown(run, fixture)).toEqual([]);
    expect(hidden(run, [...UNDENIED, ["open_large", LARGE_TOOL], ["run", LARGE_TOOL]])).toEqual([]);
  }, 240_000);

  test("guard: a subagent whose profile sets full access under a host in auto still gets the rule, since its mode is capped at auto", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "auto", childMode: "full", agent: "child", rules, label: "child-full-under-auto" });
    ok(run);
    expect(shown(run, DENIED)).toEqual([]);
    expect(hidden(run, UNDENIED)).toEqual([]);
  }, 240_000);

  test("guard: a subagent whose profile sets auto under a host in full access still gets the rule", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "full", childMode: "auto", agent: "child", rules, label: "child-auto-under-full" });
    ok(run);
    expect(shown(run, DENIED)).toEqual([]);
    expect(hidden(run, UNDENIED)).toEqual([]);
  }, 240_000);

  test("guard: in auto a denied tool stays hidden and refused on every path, in the words it has always had", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "auto", rules });
    ok(run);
    expect(shown(run, DENIED)).toEqual([]);
    expect(hidden(run, UNDENIED)).toEqual([]);
    expect(seen(run, "open_tool", SMALL_TOOL).text).toContain(`Nothing named ${SMALL_TOOL} is in the toolbox menu. Use toolbox search to find it.`);
    expect(seen(run, "run", SMALL_TOOL).text).toContain(`No tool named ${SMALL_TOOL} is in the toolbox. Use toolbox search to find it.`);
    expect(seen(run, "bridge_help", SMALL_TOOL).text).toContain(`No MCP tool named ${SMALL_TOOL} is available to this agent.`);
  }, 240_000);

  test("guard: in auto a subagent's denied tool stays hidden and refused too", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "auto", agent: "child", rules });
    ok(run);
    expect(shown(run, DENIED)).toEqual([]);
    expect(hidden(run, UNDENIED)).toEqual([]);
  }, 240_000);

  test("guard: in ask, search and open hide a denied tool", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "ask", rules, readOnly: true });
    ok(run);
    expect(shown(run, READ_ONLY)).toEqual([]);
    expect(hidden(run, [["open_large", OTHER_TOOL], ["open_tool", OTHER_TOOL]])).toEqual([]);
  }, 240_000);

  test("edge: a rule on a whole server hides all of it in auto and nothing of it in full access", async () => {
    const wholeServer = { "mcp_big_*": "deny" };
    const bigTools = DENIED.filter(([, tool]) => tool === LARGE_TOOL);
    const auto = await runPaths({ bin: FX_BIN, mode: "auto", rules: wholeServer, label: "whole-auto" });
    ok(auto);
    expect(shown(auto, [...bigTools, ...UNDENIED.filter(([, tool]) => tool === OTHER_TOOL)])).toEqual([]);
    const full = await runPaths({ bin: FX_BIN, mode: "full", rules: wholeServer, label: "whole-full" });
    ok(full);
    expect(hidden(full, [...bigTools, ...UNDENIED])).toEqual([]);
  }, 400_000);

  test("edge: with an allow rule and a deny rule for one tool, auto keeps the deny and full access ignores both", async () => {
    const both = { "mcp_fixture_*": "allow", [SMALL_TOOL]: "deny" };
    const smallTool = DENIED.filter(([, tool]) => tool === SMALL_TOOL);
    const auto = await runPaths({ bin: FX_BIN, mode: "auto", rules: both, label: "both-auto" });
    ok(auto);
    expect(shown(auto, smallTool)).toEqual([]);
    const full = await runPaths({ bin: FX_BIN, mode: "full", rules: both, label: "both-full" });
    ok(full);
    expect(hidden(full, smallTool)).toEqual([]);
  }, 400_000);

  test("edge: a rule for the bare tool name matches nothing, in every mode", async () => {
    const bare = { echo: "deny", tool_01: "deny" };
    for (const mode of ["auto", "full"] as const) {
      const run = await runPaths({ bin: FX_BIN, mode, rules: bare, label: `bare-${mode}` });
      ok(run);
      expect([mode, hidden(run, DENIED)]).toEqual([mode, []]);
    }
  }, 400_000);

  // A subagent's first toolbox menu names the tools of a list fx holds, under
  // the rules of the subagent's own mode, as the TUI's subagents' menus do
  // (src/core/subagent/agent_adapter.zig childMenuTools).
  test("an fx ask subagent's first menu names the tools of a list its parent loaded", async () => {
    const run = await runPaths({ bin: FX_BIN, mode: "auto", agent: "child", rules: {}, only: [], parentFirst: [`open_small:${SMALL_TOOL}`], label: "child-menu" });
    ok(run);
    expect(run.childPrompt).toContain("- fixture (1 tool): echo\\n");
  }, 240_000);

  test("guard: an fx ask subagent in auto under a host in full access leaves a denied tool out of its first menu", async () => {
    const run = await runPaths({
      bin: FX_BIN, mode: "full", childMode: "auto", agent: "child", rules: { [SMALL_TOOL]: "deny" }, only: [],
      parentFirst: [`open_small:${SMALL_TOOL}`], label: "child-menu-deny",
    });
    ok(run);
    // The parent, in full access, loaded the list and found the tool.
    expect(run.texts[`parent:p_open_small_${SMALL_TOOL}`]).toContain(`"name":"${SMALL_TOOL}"`);
    expect(run.childPrompt).toContain("- fixture\\n");
    expect(run.childPrompt).not.toContain("- fixture (1 tool)");
  }, 240_000);

  test("fault: a server that is down answers the same in full access and in auto", async () => {
    const auto = await runPaths({ bin: FX_BIN, mode: "auto", rules: {}, down: true, readOnly: true, label: "down-auto" });
    const full = await runPaths({ bin: FX_BIN, mode: "full", rules: {}, down: true, readOnly: true, label: "down-full" });
    ok(auto);
    ok(full);
    // A listed server that exits at start reports its startup failure: the same words in both modes.
    expect(seen(auto, "open_small", SMALL_TOOL).text).toContain("MCP server 'fixture' is unavailable:");
    for (const path of ["search", "open_small", "open_tool"] as const) {
      expect([path, seen(full, path, SMALL_TOOL).text]).toEqual([path, seen(auto, path, SMALL_TOOL).text]);
    }
  }, 400_000);
});
