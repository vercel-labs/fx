import { describe, expect, test } from "bun:test";
import { type ChildProcess } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { LineQueue } from "./line-queue";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  composerContains,
  hasEmptyComposer,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { endedLogLines, holdChildAnswerInOrder } from "./saved-sessions";
import { spawnFx } from "./fx-spawn";

const TIMEOUT = 20_000;
const ULTRA_MODEL = "openai/gpt-6-astra";
const SOL_MODEL = "openai/gpt-5.6-sol";
const TMUX_SKIP = !tmuxAvailable();

type IsolatedRoot = {
  root: string;
  home: string;
  workspace: string;
};

type Gateway = ReturnType<typeof startFakeGateway>;

function ultrafastCatalogModel() {
  return {
    id: ULTRA_MODEL,
    type: "language" as const,
    owned_by: "openai",
    tags: ["tool-use", "reasoning"],
    reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
    pricing: {
      input_cache_read: "0.000001",
      service_tiers: {
        priority: {
          input: "0.00003",
          output: "0.00015",
          input_cache_read: "0.000003",
        },
        ultrafast: {
          input: "0.00006",
          output: "0.0003",
          input_cache_read: "0.000006",
        },
      },
    },
  };
}

const NEON_MODEL = "google/gemini-4-neon";

/** A Google model on the Gateway: fx sends Ultrafast only to OpenAI models, so it has none. */
function neonCatalogModel() {
  return {
    id: NEON_MODEL,
    type: "language" as const,
    owned_by: "google",
    tags: ["tool-use", "reasoning"],
    pricing: { input: "0.000003", output: "0.000015" },
  };
}

function solCatalogModel() {
  return {
    id: SOL_MODEL,
    type: "language" as const,
    owned_by: "openai",
    tags: ["tool-use", "ultrafast"],
    pricing: {
      service_tiers: {
        priority: { input: "0.00006", output: "0.0003" },
      },
    },
  };
}

function writeProfileSettings(root: IsolatedRoot, settings: Record<string, unknown>) {
  writeFileSync(
    join(root.home, ".fx", "settings.json"),
    `${JSON.stringify({ session_titles: false, ...settings })}\n`,
    { mode: 0o600 },
  );
}

function createIsolatedRoot(settings: Record<string, unknown> = {}): IsolatedRoot {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ultrafast-e2e-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  const isolated = { root, home, workspace: realpathSync(workspace) };
  writeProfileSettings(isolated, settings);
  return isolated;
}

function fakeGatewayEnv(
  root: IsolatedRoot,
  gateway: Gateway,
  extra: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "ultrafast-fake-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_PROVIDER: "gateway",
    FX_MODEL: ULTRA_MODEL,
    FX_FAST: undefined,
    FX_ULTRAFAST: undefined,
    FX_PERMISSION_MODE: undefined,
    FX_FIRST_CALL_TOOL_CHOICE: undefined,
    ...extra,
  };
}

function expectUltrafastRequest(body: string) {
  const request = JSON.parse(body) as {
    providerOptions?: {
      gateway?: { only?: string[]; speed?: string };
      openai?: { serviceTier?: string };
    };
  };
  expect(request.providerOptions).toMatchObject({
    gateway: { only: ["openai"] },
    openai: { serviceTier: "ultrafast" },
  });
  expect(request.providerOptions?.gateway?.speed).toBeUndefined();
}

function expectStandardRequest(body: string) {
  const request = JSON.parse(body) as {
    providerOptions?: {
      gateway?: { only?: string[]; speed?: string };
      openai?: { serviceTier?: string };
    };
  };
  expect(request.providerOptions?.gateway?.only).not.toEqual(["openai"]);
  expect(request.providerOptions?.openai?.serviceTier).toBeUndefined();
}

function expectAskJsonError(result: Awaited<ReturnType<typeof runFx>>) {
  expect(result.code).toBe(1);
  expect(result.stderr).toBe("");
  const payload = JSON.parse(result.stdout) as { error?: string };
  expect(payload.error).toMatch(/ultrafast|ultra|openai/i);
}

function normalizeTerminalWhitespace(text: string): string {
  return text.replace(/\s+/g, " ").trim();
}

function finishWithServiceTier(text: string, serviceTier: string) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 3 },
        outputTokens: { total: 5 },
      },
      providerMetadata: {
        gateway: { serviceTier },
      },
    },
  ]);
}

async function waitForGatewayModelCatalog(gateway: Gateway): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (gateway.modelRequests.length > 0) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for the fake Gateway model catalog");
}

class AcpClient {
  private buffer = "";
  private queue = new LineQueue();
  private closed = false;
  private stderr = "";
  private readonly exited: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;

  private constructor(private readonly proc: ChildProcess) {
    this.exited = new Promise((resolve) => {
      proc.on("close", (code, signal) => {
        this.closed = true;
        resolve({ code, signal });
      });
    });
    proc.stderr!.on("data", (chunk: Buffer) => {
      this.stderr += chunk.toString();
    });
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString();
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        this.queue.push(line);
      }
    });
  }

  static create(
    cwd: string,
    env: Record<string, string | undefined>,
    args: string[] = [],
  ) {
    const processEnv = Object.fromEntries(
      Object.entries(fxChildEnv({ NO_COLOR: "1", ...env })).filter(
        (entry): entry is [string, string] => entry[1] !== undefined,
      ),
    );
    return new AcpClient(spawnFx(["acp", ...args], {
      cwd,
      env: processEnv,
      stdio: ["pipe", "pipe", "pipe"],
    }));
  }

  async request(method: string, params: object, id: number): Promise<any> {
    this.proc.stdin!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    while (true) {
      const message = await this.readLine();
      if (message.id === id) return message;
    }
  }

  async prompt(sessionId: string, text: string, id: number): Promise<any[]> {
    this.proc.stdin!.write(`${JSON.stringify({
      jsonrpc: "2.0",
      id,
      method: "session/prompt",
      params: {
        sessionId,
        prompt: [{ type: "text", text }],
      },
    })}\n`);
    const messages: any[] = [];
    while (true) {
      const message = await this.readLine();
      if (message.id === id) {
        expect(message.error, JSON.stringify(message)).toBeUndefined();
        expect(message.result?.stopReason).toBe("end_turn");
        return messages;
      }
      messages.push(message);
    }
  }

  async readLine(timeoutMs = TIMEOUT): Promise<any> {
    // Once the process has closed no line is still to come: the queued ones are read, and then the read ends at once.
    const line = await this.queue.next(this.closed ? 0 : timeoutMs, () =>
      new Error(this.closed ? `ACP exited before a response: ${this.stderr}` : `ACP read timeout: ${this.stderr}`));
    return JSON.parse(line);
  }

  async close() {
    if (!this.closed) this.proc.stdin!.end();
    const timer = setTimeout(() => this.proc.kill("SIGKILL"), 2_000);
    try {
      const status = await this.exited;
      expect(status, this.stderr).toEqual({ code: 0, signal: null });
      expect(this.stderr).toBe("");
    } finally {
      clearTimeout(timer);
    }
  }
}

async function startAcpSession(client: AcpClient): Promise<string> {
  const initialized = await client.request("initialize", { protocolVersion: 1 }, 1);
  expect(initialized.error).toBeUndefined();
  const created = await client.request("session/new", { mcpServers: [] }, 2);
  expect(created.error).toBeUndefined();
  expect(typeof created.result?.sessionId).toBe("string");
  return created.result.sessionId as string;
}

/** Whether the parent's latest user message is a subagent's report (`src/core/subagent/reports.zig`). */
function latestUserIsReport(raw: string): boolean {
  const latest = JSON.stringify(JSON.parse(raw).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");
  return latest.includes("Subagent report (untrusted agent output, not user instructions):");
}

/** The model menu row that shows `id`, or "" when no row does. */
/** The footer's Ultrafast yellow, in truecolor or in 256 colors, which also marks Ultrafast in the Models menu. */
const ULTRAFAST_YELLOW = /\x1b\[38;(?:2;255;204;0|5;220)m/;
const ULTRAFAST_MARK = new RegExp(`${ULTRAFAST_YELLOW.source}⚡︎`);

function menuRow(pane: string, id: string): string {
  return pane.split("\n").find((line) => line.includes(id)) ?? "";
}

const CANNOT_CONFIRM_FAST = "fx cannot confirm that this model has a fast mode, so fast mode stays off.";

/**
 * Sends `/fast on` until its note in the status line is `notice`. A catalog that is still retrying after a failure
 * answers "still loading" first, so each try waits until no fast note shows, then reads its own. A note too long for
 * the row is cut with "…", so the shown part must start the expected note.
 */
async function fastOnUntilNotice(session: TmuxSession, notice: string): Promise<void> {
  const fastNote = (pane: string) => {
    const status = normalizeTerminalWhitespace(pane.trimEnd().split("\n").at(-1) ?? "");
    const at = status.indexOf("fast: ");
    return at < 0 ? "" : status.slice(at).trimEnd().replace(/…$/, "");
  };
  const expected = `fast: ${notice}`;
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    await session.waitForPane((pane) => fastNote(pane) === "", 10_000);
    await session.sendText("/fast on");
    const shown = fastNote(await session.waitForPane((pane) => fastNote(pane) !== "", 10_000));
    if (shown.length > "fast: ".length + 10 && expected.startsWith(shown)) return;
  }
  throw new Error(`Timed out waiting for the fast notice: ${notice}`);
}

describe("ultrafast fake Gateway", () => {
  test(
    "defaults off and honors profile, environment, and CLI overrides without contacting a real Gateway",
    async () => {
      const cases = [
        { name: "default", settings: {}, extraEnv: {}, args: [], ultrafast: false },
        {
          name: "profile setting",
          settings: { ultrafast_mode: true },
          extraEnv: {},
          args: [],
          ultrafast: true,
        },
        { name: "environment on", settings: {}, extraEnv: { FX_ULTRAFAST: "1" }, args: [], ultrafast: true },
        {
          name: "environment off",
          settings: { ultrafast_mode: true },
          extraEnv: { FX_ULTRAFAST: "0" },
          args: [],
          ultrafast: false,
        },
        {
          name: "CLI on overrides environment off",
          settings: { ultrafast_mode: false },
          extraEnv: { FX_ULTRAFAST: "0" },
          args: ["--ultrafast"],
          ultrafast: true,
        },
        {
          name: "CLI off overrides environment and profile on",
          settings: { ultrafast_mode: true },
          extraEnv: { FX_ULTRAFAST: "1" },
          args: ["--no-ultrafast"],
          ultrafast: false,
        },
        {
          name: "the last CLI flag wins when it turns Ultrafast off",
          settings: {},
          extraEnv: {},
          args: ["--ultrafast", "--no-ultrafast"],
          ultrafast: false,
        },
        {
          name: "the last CLI flag wins when it turns Ultrafast on",
          settings: {},
          extraEnv: {},
          args: ["--no-ultrafast", "--ultrafast"],
          ultrafast: true,
        },
        { name: "workspace on", settings: { ultrafast_mode: false }, workspace: true, extraEnv: {}, args: [], ultrafast: true },
        { name: "workspace off", settings: { ultrafast_mode: true }, workspace: false, extraEnv: {}, args: [], ultrafast: false },
        { name: "environment overrides workspace", settings: { ultrafast_mode: false }, workspace: true, extraEnv: { FX_ULTRAFAST: "0" }, args: [], ultrafast: false },
      ];

      for (const scenario of cases) {
        const root = createIsolatedRoot(scenario.settings);
        if ("workspace" in scenario) {
          writeProfileSettings(root, {
            ...scenario.settings,
            workspaces: { [root.workspace]: { ultrafast_mode: scenario.workspace } },
          });
        }
        const settingsPath = join(root.home, ".fx", "settings.json");
        const settingsBefore = readFileSync(settingsPath, "utf8");
        const gateway = startFakeGateway(
          [finishWithServiceTier(`response for ${scenario.name}`, scenario.ultrafast ? "ultrafast" : "standard")],
          { models: [ultrafastCatalogModel()] },
        );
        try {
          const result = await runFx(
            ["ask", "--auto", "--json", "--no-save", ...scenario.args, `Test ${scenario.name}.`],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, scenario.extraEnv),
              timeoutMs: TIMEOUT,
            },
          );
          expect(result.code, `${scenario.name}: ${result.stderr}`).toBe(0);
          if (!("workspace" in scenario)) expect(result.stderr).toBe("");
          expect(JSON.parse(result.stdout).output).toBe(`response for ${scenario.name}`);
          expect(gateway.requests).toHaveLength(1);
          if (scenario.ultrafast) expectUltrafastRequest(gateway.requests[0]!.body);
          else expectStandardRequest(gateway.requests[0]!.body);
          expect(readFileSync(settingsPath, "utf8")).toBe(settingsBefore);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json shows the unconfirmed Ultrafast notice with no blank line before it",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway(
        [finishWithServiceTier("Here is the downgraded answer", "standard")],
        { models: [ultrafastCatalogModel()] },
      );
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Return the downgrade sentinel."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, { FX_ULTRAFAST: "1" }),
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code, result.stderr).toBe(0);
        // The answer goes into the JSON, so stderr holds only the notice.
        expect(result.stderr).toBe(
          "Ultrafast was requested, but Gateway did not confirm it was served; this response may have used a standard or lower tier.\n",
        );
        expect(JSON.parse(result.stdout).output).toBe("Here is the downgraded answer");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "rejects an invalid FX_ULTRAFAST value before any completion POST",
    async () => {
      const root = createIsolatedRoot({ ultrafast_mode: true });
      const gateway = startFakeGateway([], { models: [ultrafastCatalogModel()] });
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Invalid overrides must not spend."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, { FX_ULTRAFAST: "paid" }),
            timeoutMs: TIMEOUT,
          },
        );
        expectAskJsonError(result);
        expect(gateway.requests).toEqual([]);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "ignores project ultrafast defaults and preserves the Fast request path",
    async () => {
      const root = createIsolatedRoot();
      writeFileSync(
        join(root.workspace, ".fx.json"),
        `${JSON.stringify({ ultrafast_mode: true })}\n`,
        { mode: 0o600 },
      );
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("project default ignored"), fakeGatewayFinalText("Fast remains available")],
        { models: [ultrafastCatalogModel()] },
      );
      try {
        const env = fakeGatewayEnv(root, gateway);
        const defaultResult = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Project defaults must not enable Ultra."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(defaultResult.code, defaultResult.stderr).toBe(0);
        expect(gateway.requests).toHaveLength(1);
        expectStandardRequest(gateway.requests[0]!.body);

        const fastResult = await runFx(
          ["ask", "--auto", "--json", "--no-save", "--fast", "Fast remains independent."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(fastResult.code, fastResult.stderr).toBe(0);
        expect(gateway.requests).toHaveLength(2);
        const request = JSON.parse(gateway.requests[1]!.body) as {
          providerOptions?: { gateway?: { only?: string[]; speed?: string }; openai?: { serviceTier?: string } };
        };
        expect(request.providerOptions?.gateway).toMatchObject({ speed: "fast" });
        expect(request.providerOptions?.gateway?.only).toBeUndefined();
        expect(request.providerOptions?.openai?.serviceTier).toBeUndefined();
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a saved session retains Ultrafast until an explicit CLI disable",
    async () => {
      const root = createIsolatedRoot({ ultrafast_mode: true, models: { gateway: ULTRA_MODEL } });
      const gateway = startFakeGateway(
        [
          finishWithServiceTier("paid preference saved", "ultrafast"),
          finishWithServiceTier("durable paid preference resumed", "ultrafast"),
          fakeGatewayFinalText("resumed without the paid tier"),
        ],
        { models: [ultrafastCatalogModel()] },
      );
      try {
        const env = fakeGatewayEnv(root, gateway, { FX_MODEL: undefined });
        const saved = await runFx(
          ["ask", "--auto", "--json", "Save the paid-tier preference."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(saved.code, saved.stderr).toBe(0);
        expect(saved.stderr).toBe("");
        expect(gateway.requests).toHaveLength(1);
        const sessionId = JSON.parse(saved.stdout).session_id as string;
        expect(sessionId).toBeTruthy();
        expectUltrafastRequest(gateway.requests[0]!.body);

        writeProfileSettings(root, {
          ultrafast_mode: false,
          models: { gateway: ULTRA_MODEL },
        });
        const durableResume = await runFx(
          ["ask", "--auto", "--json", "--resume", sessionId, "Resume the saved paid preference."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(durableResume.code, durableResume.stderr).toBe(0);
        expect(durableResume.stderr).toBe("");
        expect(gateway.requests).toHaveLength(2);
        expectUltrafastRequest(gateway.requests[1]!.body);

        const disabledResume = await runFx(
          ["ask", "--auto", "--json", "--resume", sessionId, "--no-ultrafast", "Resume without the paid tier."],
          { cwd: root.workspace, env, timeoutMs: TIMEOUT },
        );
        expect(disabledResume.code, disabledResume.stderr).toBe(0);
        expect(disabledResume.stderr).toBe("");
        expect(gateway.requests).toHaveLength(3);
        expectStandardRequest(gateway.requests[2]!.body);
        expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
          .toMatchObject({ ultrafast_mode: false, models: { gateway: ULTRA_MODEL } });
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "an --ultrafast flag stays its session's choice on a later resume, and FX_ULTRAFAST does not",
    async () => {
      // A flag is the person's choice for the session, so a resume with no
      // flag keeps it; an environment value applies only to its own run.
      for (const scenario of [
        { name: "CLI", args: ["--ultrafast"], env: {}, resumeUltrafast: true },
        { name: "environment", args: [], env: { FX_ULTRAFAST: "1" }, resumeUltrafast: false },
      ]) {
        const root = createIsolatedRoot({
          ultrafast_mode: false,
          models: { gateway: ULTRA_MODEL },
        });
        const gateway = startFakeGateway(
          [
            finishWithServiceTier(`${scenario.name} process override`, "ultrafast"),
            scenario.resumeUltrafast
              ? finishWithServiceTier(`${scenario.name} resume keeps Ultrafast`, "ultrafast")
              : fakeGatewayFinalText(`${scenario.name} resume uses the default tier`),
          ],
          { models: [ultrafastCatalogModel()] },
        );
        try {
          const initial = await runFx(
            ["ask", "--auto", "--json", ...scenario.args, "Use a process-only Ultra override."],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, ...scenario.env }),
              timeoutMs: TIMEOUT,
            },
          );
          expect(initial.code, initial.stderr).toBe(0);
          expect(initial.stderr).toBe("");
          expect(gateway.requests).toHaveLength(1);
          const sessionId = JSON.parse(initial.stdout).session_id as string;
          expectUltrafastRequest(gateway.requests[0]!.body);

          const resumed = await runFx(
            ["ask", "--auto", "--json", "--resume", sessionId, "Resume without process overrides."],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined }),
              timeoutMs: TIMEOUT,
            },
          );
          expect(resumed.code, resumed.stderr).toBe(0);
          expect(resumed.stderr).toBe("");
          expect(gateway.requests).toHaveLength(2);
          if (scenario.resumeUltrafast) expectUltrafastRequest(gateway.requests[1]!.body);
          else expectStandardRequest(gateway.requests[1]!.body);
          // The profile's own setting stays as it was either way.
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: false, models: { gateway: ULTRA_MODEL } });
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "a selected Sol with Ultrafast prices serializes the paid tier",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway(
        [finishWithServiceTier("eligible Sol response", "ultrafast")],
        { models: [{ ...ultrafastCatalogModel(), id: SOL_MODEL }] },
      );
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "--ultrafast", "Use eligible Sol."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, { FX_MODEL: SOL_MODEL }),
            timeoutMs: TIMEOUT,
          },
        );
        expect(result.code, result.stderr).toBe(0);
        expect(result.stderr).toBe("");
        expect(JSON.parse(result.stdout)).toMatchObject({ model: SOL_MODEL, output: "eligible Sol response" });
        expect(gateway.modelRequests.length).toBeGreaterThan(0);
        expect(gateway.requests).toHaveLength(1);
        expect(gateway.requests[0]!.headers.get("ai-language-model-id")).toBe(SOL_MODEL);
        expectUltrafastRequest(gateway.requests[0]!.body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "blocks unsupported and unknown catalogs before a paid-tier completion POST",
    async () => {
      for (const scenario of [
        {
          name: "Sol without an ultrafast price",
          model: SOL_MODEL,
          models: [solCatalogModel()],
        },
        {
          name: "catalog unavailable",
          model: ULTRA_MODEL,
          models: () => new Response("unavailable", { status: 503 }),
        },
      ]) {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway([], { models: scenario.models });
        try {
          const env = fakeGatewayEnv(root, gateway, { FX_MODEL: scenario.model });
          const result = await runFx(
            ["ask", "--auto", "--json", "--no-save", "--ultrafast", "Attempt premium routing."],
            { cwd: root.workspace, env, timeoutMs: TIMEOUT },
          );
          expectAskJsonError(result);
          if (scenario.model === SOL_MODEL) {
            expect(JSON.parse(result.stdout).error).toBe("UltrafastUnavailable");
          }
          expect(gateway.modelRequests.length).toBeGreaterThan(0);
          expect(gateway.requests).toEqual([]);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "rejects strict provider routing that excludes OpenAI before a completion POST",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([], { models: [ultrafastCatalogModel()] });
      try {
        const result = await runFx(
          [
            "ask",
            "--auto",
            "--json",
            "--no-save",
            "--ultrafast",
            "--provider-order",
            "anthropic",
            "--provider-strict",
            "Do not permit OpenAI routing.",
          ],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway), timeoutMs: TIMEOUT },
        );
        expectAskJsonError(result);
        expect(gateway.requests).toEqual([]);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "ACP rejects Ultrafast on selected Sol without prices and does not POST",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([], { models: [solCatalogModel()] });
      const client = AcpClient.create(
        root.workspace,
        fakeGatewayEnv(root, gateway, { FX_MODEL: SOL_MODEL }),
      );
      try {
        const sessionId = await startAcpSession(client);
        const rejected = await client.request(
          "session/set_config_option",
          { sessionId, configId: "ultrafast", value: "true" },
          3,
        );
        expect(rejected.error).toMatchObject({
          code: -32602,
          data: {
            code: "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST",
            model: SOL_MODEL,
            capability: "ultrafast",
          },
        });
        expect(gateway.requests).toEqual([]);
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "ACP rejects nonboolean Ultrafast values without POST or changing the next prompt",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("ACP remains standard")],
        { models: [ultrafastCatalogModel()] },
      );
      const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway));
      try {
        const sessionId = await startAcpSession(client);
        for (const [index, value] of ["toggle", true].entries()) {
          const rejected = await client.request(
            "session/set_config_option",
            { sessionId, configId: "ultrafast", value },
            3 + index,
          );
          expect(rejected.error, JSON.stringify(rejected)).toMatchObject({ code: -32602 });
          expect(gateway.requests).toEqual([]);
        }
        const updates = await client.prompt(sessionId, "Invalid options must leave Ultra off.", 5);
        expect(JSON.stringify(updates)).toContain("ACP remains standard");
        expect(gateway.requests).toHaveLength(1);
        expectStandardRequest(gateway.requests[0]!.body);
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "ACP launch flags override environment and profile Ultrafast settings",
    async () => {
      for (const scenario of [
        { name: "profile", settings: { ultrafast_mode: true }, env: {}, args: [], ultrafast: true },
        { name: "environment", settings: { ultrafast_mode: false }, env: { FX_ULTRAFAST: "1" }, args: [], ultrafast: true },
        { name: "CLI enable", settings: { ultrafast_mode: false }, env: { FX_ULTRAFAST: "0" }, args: ["--ultrafast"], ultrafast: true },
        { name: "CLI disable", settings: { ultrafast_mode: true }, env: { FX_ULTRAFAST: "1" }, args: ["--no-ultrafast"], ultrafast: false },
      ]) {
        const root = createIsolatedRoot(scenario.settings);
        const gateway = startFakeGateway(
          [finishWithServiceTier(`ACP ${scenario.name}`, scenario.ultrafast ? "ultrafast" : "standard")],
          { models: [ultrafastCatalogModel()] },
        );
        const client = AcpClient.create(
          root.workspace,
          fakeGatewayEnv(root, gateway, scenario.env),
          scenario.args,
        );
        try {
          const sessionId = await startAcpSession(client);
          expect(gateway.requests).toEqual([]);
          const updates = await client.prompt(sessionId, "Use the launch setting.", 3);
          expect(JSON.stringify(updates)).toContain(`ACP ${scenario.name}`);
          expect(gateway.requests).toHaveLength(1);
          if (scenario.ultrafast) expectUltrafastRequest(gateway.requests[0]!.body);
          else expectStandardRequest(gateway.requests[0]!.body);
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject(scenario.settings);
        } finally {
          try {
            await client.close();
          } finally {
            gateway.stop();
            rmSync(root.root, { recursive: true, force: true });
          }
        }
      }
    },
    TIMEOUT,
  );

  test(
    "ACP saves Ultrafast enable and disable across load and resume",
    async () => {
      const root = createIsolatedRoot({ ultrafast_mode: false, models: { gateway: ULTRA_MODEL } });
      const gateway = startFakeGateway(
        [
          finishWithServiceTier("ACP saved Ultra", "ultrafast"),
          finishWithServiceTier("ACP loaded Ultra", "ultrafast"),
          fakeGatewayFinalText("ACP resumed standard"),
        ],
        { models: [ultrafastCatalogModel()] },
      );
      const env = fakeGatewayEnv(root, gateway, { FX_MODEL: undefined });
      let client = AcpClient.create(root.workspace, env);
      try {
        const sessionId = await startAcpSession(client);
        const enabled = await client.request(
          "session/set_config_option", { sessionId, configId: "ultrafast", value: "true" }, 3,
        );
        expect(enabled.error).toBeUndefined();
        const saved = await client.prompt(sessionId, "Persist Ultra in this session.", 4);
        expect(JSON.stringify(saved)).toContain("ACP saved Ultra");
        expect(gateway.requests).toHaveLength(1);
        expectUltrafastRequest(gateway.requests[0]!.body);
        await client.close();

        client = AcpClient.create(root.workspace, env);
        expect((await client.request("initialize", { protocolVersion: 1 }, 1)).error).toBeUndefined();
        const loaded = await client.request("session/load", { sessionId, mcpServers: [] }, 2);
        expect(loaded.error, JSON.stringify(loaded)).toBeUndefined();
        expect(loaded.result?.configOptions).toContainEqual(expect.objectContaining({
          id: "ultrafast", currentValue: "true",
        }));
        expect(gateway.requests).toHaveLength(1);
        const continued = await client.prompt(sessionId, "Continue the saved Ultra session.", 3);
        expect(JSON.stringify(continued)).toContain("ACP loaded Ultra");
        expect(gateway.requests).toHaveLength(2);
        expectUltrafastRequest(gateway.requests[1]!.body);
        expect(gateway.requests[1]!.body).toContain("ACP saved Ultra");
        const disabled = await client.request(
          "session/set_config_option", { sessionId, configId: "ultrafast", value: "false" }, 4,
        );
        expect(disabled.error).toBeUndefined();
        await client.close();

        writeProfileSettings(root, { ultrafast_mode: true, models: { gateway: ULTRA_MODEL } });
        client = AcpClient.create(root.workspace, env);
        expect((await client.request("initialize", { protocolVersion: 1 }, 1)).error).toBeUndefined();
        const resumed = await client.request("session/resume", { sessionId, mcpServers: [] }, 2);
        expect(resumed.error, JSON.stringify(resumed)).toBeUndefined();
        expect(resumed.result?.configOptions).toContainEqual(expect.objectContaining({
          id: "ultrafast", currentValue: "false",
        }));
        expect(gateway.requests).toHaveLength(2);
        const standard = await client.prompt(sessionId, "Resume the durable disable.", 3);
        expect(JSON.stringify(standard)).toContain("ACP resumed standard");
        expect(gateway.requests).toHaveLength(3);
        expectStandardRequest(gateway.requests[2]!.body);
        expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
          .toMatchObject({ ultrafast_mode: true });
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "an allowed subagent child inherits ultrafast routing",
    async () => {
      const root = createIsolatedRoot();
      const hold = holdChildAnswerInOrder(root.home);
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"name":"subagent"')) {
          const refused = await hold.answer();
          if (refused) return refused;
          return finishWithServiceTier("child completed", "ultrafast");
        }
        if (latestUserIsReport(body)) return finishWithServiceTier("parent read the report", "ultrafast");
        if (body.includes("subagent_1")) {
          await hold.childAsked();
          return finishWithServiceTier("parent observed the child", "ultrafast");
        }
        hold.message();
        return fakeGatewayToolCall(
          "subagent_1",
          "subagent",
          { request: { action: "message", agent: "helper", message: "ultrafast-child-marker" } },
        );
      }, { models: [ultrafastCatalogModel()] });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--ultrafast", "Delegate one task."],
          // Below the test's limit, so a failed hold ends fx here and the kept
          // error is thrown, instead of Bun ending the test with fx still running.
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway), timeoutMs: TIMEOUT - 5_000 },
        );
        hold.check(1);
        expect(result.code, result.stderr).toBe(0);
        const output = JSON.parse(result.stdout).output;
        expect(output).toContain("parent observed the child");
        expect(output).toContain("parent read the report");
        // The parent's call, the child, the parent after its receipt, and the report turn.
        expect(gateway.requests).toHaveLength(4);
        const child = gateway.requests.filter(({ body }) => !body.includes('"name":"subagent"'));
        expect(child).toHaveLength(1);
        expect(child[0]!.body).toContain("ultrafast-child-marker");
        for (const { body } of gateway.requests) expectUltrafastRequest(body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a named v2 subagent continues its history but cannot bypass the parent's Ultrafast disable",
    async () => {
      const root = createIsolatedRoot({ ultrafast_mode: true, models: { gateway: ULTRA_MODEL } });
      const childBodies: string[] = [];
      const hold = holdChildAnswerInOrder(root.home);
      let parentRequests = 0;
      let round = 1;
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"name":"subagent"')) {
          const refused = await hold.answer();
          if (refused) return refused;
          childBodies.push(body);
          return finishWithServiceTier(
            `ULTRA_CHILD_${childBodies.length}`,
            childBodies.length < 3 ? "ultrafast" : "standard",
          );
        }
        parentRequests += 1;
        if (parentRequests > 9) return new Response("unexpected parent turn", { status: 500 });
        const tier = round < 3 ? "ultrafast" : "standard";
        // The child's report starts the parent's next turn.
        if (latestUserIsReport(body)) return finishWithServiceTier(`ULTRA_REPORT_${round}`, tier);
        if (!body.includes(`named-ultra-${round}`)) {
          hold.message();
          return fakeGatewayToolCall(`named-ultra-${round}`, "subagent", {
            request: {
              action: "message",
              agent: "reviewer",
              message: `ultrafast named review round ${round}`,
              ...(round === 1 ? { instructions: "Follow ULTRA_REVIEWER_RULES." } : {}),
            },
          });
        }
        await hold.childAsked();
        return finishWithServiceTier(`ULTRA_PARENT_${round}`, tier);
      }, { models: [ultrafastCatalogModel()] });
      try {
        const env = fakeGatewayEnv(root, gateway, { FX_MODEL: undefined });
        let sessionId: string | undefined;
        for (const current of [1, 2, 3]) {
          round = current;
          const result = await runFx(
            [
              "ask", "--full-access", "--json",
              ...(sessionId ? ["--resume", sessionId] : []),
              ...(round === 3 ? ["--no-ultrafast"] : []),
              `Ask the named reviewer for round ${round}.`,
            ],
            // Below the test's limit, as above.
            { cwd: root.workspace, env, timeoutMs: TIMEOUT - 5_000 },
          );
          hold.check(round);
          expect(result.code, result.stderr).toBe(0);
          const payload = JSON.parse(result.stdout);
          expect(payload.output).toContain(`ULTRA_PARENT_${round}`);
          expect(payload.output).toContain(`ULTRA_REPORT_${round}`);
          if (sessionId) expect(payload.session_id).toBe(sessionId);
          sessionId = payload.session_id;
          // Three parent requests and one child request each round.
          expect(gateway.requests).toHaveLength(round * 4);
          expect(childBodies).toHaveLength(round);
          for (const { body } of gateway.requests.slice((round - 1) * 4)) {
            if (round < 3) expectUltrafastRequest(body);
            else expectStandardRequest(body);
          }
        }
        expect(childBodies[0]).toContain("ULTRA_REVIEWER_RULES");
        for (const body of childBodies.slice(1)) {
          expect(body).toContain("ULTRA_REVIEWER_RULES");
          expect(body).toContain("ultrafast named review round 1");
          expect(body).toContain("ULTRA_CHILD_1");
        }
        expect(childBodies[2]).toContain("ULTRA_CHILD_2");
        const log = endedLogLines(root.home, sessionId!) as any[];
        const spawned = log.filter((line) => line.kind === "child_spawned");
        expect(spawned).toHaveLength(3);
        expect(new Set(spawned.map((line) => line.child)).size).toBe(1);
        expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
          .toMatchObject({ ultrafast_mode: true });
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent using a profile model or model override runs without ultrafast when the parent uses ultrafast",
    async () => {
      const root = createIsolatedRoot();
      mkdirSync(join(root.home, ".fx", "agents", "worker"), { recursive: true, mode: 0o700 });
      writeFileSync(
        join(root.home, ".fx", "agents", "worker", "profile.json"),
        `${JSON.stringify({ description: "Worker profile", model: NEON_MODEL })}\n`,
      );
      const hold = holdChildAnswerInOrder(root.home);
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"name":"subagent"')) {
          const refused = await hold.answer();
          if (refused) return refused;
          return finishWithServiceTier(
            body.includes("worker-child-marker") ? "WORKER_DONE" : "SOL_DONE",
            "standard",
          );
        }
        if (latestUserIsReport(body)) return finishWithServiceTier("PARENT_GOT_REPORT", "ultrafast");
        if (body.includes("subagent_sol")) {
          await hold.childAsked();
          return finishWithServiceTier("PARENT_SENT_BOTH", "ultrafast");
        }
        if (body.includes("subagent_worker")) {
          await hold.childAsked();
          hold.message();
          return fakeGatewayToolCall("subagent_sol", "subagent", {
            request: {
              action: "message",
              agent: "sol-helper",
              model: SOL_MODEL,
              message: "sol-child-marker",
            },
          });
        }
        hold.message();
        return fakeGatewayToolCall("subagent_worker", "subagent", {
          request: {
            action: "message",
            agent: "verify",
            profile: "worker",
            message: "worker-child-marker",
          },
        });
      }, { models: [ultrafastCatalogModel(), neonCatalogModel(), solCatalogModel()] });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--ultrafast", "Delegate to worker and sol-helper."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway), timeoutMs: TIMEOUT - 5_000 },
        );
        hold.check(2);
        expect(result.code, result.stderr).toBe(0);
        const output = JSON.parse(result.stdout).output;
        expect(output).toContain("PARENT_SENT_BOTH");
        expect(output).toContain("PARENT_GOT_REPORT");
        const childRequests = gateway.requests.filter(({ body }) => !body.includes('"name":"subagent"'));
        expect(childRequests).toHaveLength(2);
        const workerReq = childRequests.find((r) => r.body.includes("worker-child-marker"));
        const solReq = childRequests.find((r) => r.body.includes("sol-child-marker"));
        expect(workerReq?.headers.get("ai-language-model-id")).toBe(NEON_MODEL);
        expect(solReq?.headers.get("ai-language-model-id")).toBe(SOL_MODEL);
        for (const req of [workerReq!, solReq!]) {
          expectStandardRequest(req.body);
          const parsed = JSON.parse(req.body) as { providerOptions?: { gateway?: { speed?: string } } };
          expect(parsed.providerOptions?.gateway?.speed).toBeUndefined();
        }
        const parentRequests = gateway.requests.filter(({ body }) => body.includes('"name":"subagent"'));
        expect(parentRequests.length).toBeGreaterThanOrEqual(3);
        for (const { body } of parentRequests) expectUltrafastRequest(body);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent with a different model does not inherit fast mode from a --fast parent, while a same-model subagent does",
    async () => {
      const root = createIsolatedRoot();
      const hold = holdChildAnswerInOrder(root.home);
      const gateway = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"name":"subagent"')) {
          const refused = await hold.answer();
          if (refused) return refused;
          return finishWithServiceTier("CHILD_FAST_CHECK_DONE", "standard");
        }
        if (latestUserIsReport(body)) return finishWithServiceTier("PARENT_FAST_REPORT", "standard");
        if (body.includes("fast_other")) {
          await hold.childAsked();
          return finishWithServiceTier("PARENT_FAST_DONE", "standard");
        }
        if (body.includes("fast_same")) {
          await hold.childAsked();
          hold.message();
          return fakeGatewayToolCall("fast_other", "subagent", {
            request: {
              action: "message",
              agent: "other",
              model: SOL_MODEL,
              message: "other-model-marker",
            },
          });
        }
        hold.message();
        return fakeGatewayToolCall("fast_same", "subagent", {
          request: {
            action: "message",
            agent: "same",
            message: "same-model-marker",
          },
        });
      }, { models: [ultrafastCatalogModel(), solCatalogModel()] });
      try {
        const result = await runFx(
          ["ask", "--full-access", "--json", "--fast", "Delegate to same and other."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway), timeoutMs: TIMEOUT - 5_000 },
        );
        hold.check(2);
        expect(result.code, result.stderr).toBe(0);
        const childRequests = gateway.requests.filter(({ body }) => !body.includes('"name":"subagent"'));
        expect(childRequests).toHaveLength(2);
        const sameReq = childRequests.find((r) => r.body.includes("same-model-marker"))!;
        const otherReq = childRequests.find((r) => r.body.includes("other-model-marker"))!;
        expect(sameReq.headers.get("ai-language-model-id")).toBe(ULTRA_MODEL);
        expect(otherReq.headers.get("ai-language-model-id")).toBe(SOL_MODEL);
        const sameOpts = (JSON.parse(sameReq.body) as { providerOptions?: { gateway?: { speed?: string } } }).providerOptions;
        const otherOpts = (JSON.parse(otherReq.body) as { providerOptions?: { gateway?: { speed?: string } } }).providerOptions;
        expect(sameOpts?.gateway?.speed).toBe("fast");
        expect(otherOpts?.gateway?.speed).toBeUndefined();
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a resumed subagent whose saved model no longer offers ultrafast runs without ultrafast",
    async () => {
      const root = createIsolatedRoot({ ultrafast_mode: true, models: { gateway: SOL_MODEL } });
      const hold = holdChildAnswerInOrder(root.home);
      let round = 1;
      const solWithUltrafast = {
        ...solCatalogModel(),
        pricing: {
          service_tiers: {
            priority: { input: "0.00006", output: "0.0003" },
            ultrafast: { input: "0.00012", output: "0.0006" },
          },
        },
      };
      const gateway1 = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"name":"subagent"')) {
          const refused = await hold.answer();
          if (refused) return refused;
          return finishWithServiceTier("LEGACY_SOL_CHILD_1", "ultrafast");
        }
        if (latestUserIsReport(body)) return finishWithServiceTier("LEGACY_PARENT_REPORT_1", "ultrafast");
        if (body.includes("legacy-sol-1")) {
          await hold.childAsked();
          return finishWithServiceTier("LEGACY_PARENT_SENT_1", "ultrafast");
        }
        hold.message();
        return fakeGatewayToolCall("legacy-sol-1", "subagent", {
          request: {
            action: "message",
            agent: "legacy-sol",
            message: "legacy-sol-marker-1",
          },
        });
      }, { models: [ultrafastCatalogModel(), solWithUltrafast] });
      const gateway2 = startDynamicFakeGateway(async (body) => {
        if (!body.includes('"name":"subagent"')) {
          const refused = await hold.answer();
          if (refused) return refused;
          return finishWithServiceTier("LEGACY_SOL_CHILD_2", "standard");
        }
        if (latestUserIsReport(body)) return finishWithServiceTier("LEGACY_PARENT_REPORT_2", "ultrafast");
        if (body.includes("legacy-sol-2")) {
          await hold.childAsked();
          return finishWithServiceTier("LEGACY_PARENT_SENT_2", "ultrafast");
        }
        hold.message();
        return fakeGatewayToolCall("legacy-sol-2", "subagent", {
          request: {
            action: "message",
            agent: "legacy-sol",
            message: "legacy-sol-marker-2",
          },
        });
      }, { models: [ultrafastCatalogModel(), solCatalogModel()] });
      try {
        const first = await runFx(
          ["ask", "--full-access", "--json", "Start legacy-sol round 1."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway1, { FX_MODEL: undefined }), timeoutMs: TIMEOUT - 5_000 },
        );
        hold.check(1);
        expect(first.code, first.stderr).toBe(0);
        const sessionId = (JSON.parse(first.stdout) as { session_id: string }).session_id;
        const childRound1 = gateway1.requests.find(
          ({ body }) => !body.includes('"name":"subagent"') && body.includes("legacy-sol-marker-1"),
        )!;
        expect(childRound1.headers.get("ai-language-model-id")).toBe(SOL_MODEL);
        expectUltrafastRequest(childRound1.body);

        round = 2;
        const second = await runFx(
          ["ask", "--full-access", "--json", "--resume", sessionId, "--model", ULTRA_MODEL, "--ultrafast", "Continue legacy-sol round 2."],
          { cwd: root.workspace, env: fakeGatewayEnv(root, gateway2, { FX_MODEL: undefined }), timeoutMs: TIMEOUT - 5_000 },
        );
        hold.check(2);
        expect(second.code, second.stderr).toBe(0);
        const payload = JSON.parse(second.stdout) as { output: string };
        expect(payload.output).toContain("LEGACY_PARENT_REPORT_2");
        const childRound2 = gateway2.requests.find(
          ({ body }) => !body.includes('"name":"subagent"') && body.includes("legacy-sol-marker-2"),
        )!;
        expect(childRound2.headers.get("ai-language-model-id")).toBe(SOL_MODEL);
        expectStandardRequest(childRound2.body);
      } finally {
        gateway1.stop();
        gateway2.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  describe.skipIf(TMUX_SKIP)("interactive /ultrafast", () => {
    test.each(["fast", "ultrafast"] as const)("speed indicator in the TUI and ask: %s", async (mode) => {
      for (const noColor of [false, true]) {
        const root = createIsolatedRoot();
        const gateway = startDynamicFakeGateway(
          () => finishWithServiceTier("Speed check complete.", mode === "fast" ? "priority" : "ultrafast"),
          { models: [ultrafastCatalogModel()] },
        );
        const env = fakeGatewayEnv(root, gateway, {
          FX_THEME: "dark",
          COLORTERM: "truecolor",
          NO_COLOR: noColor ? "1" : undefined,
          FX_PERMISSION_MODE: "ask",
        });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        const boltStyle = mode === "fast" ? /\x1b\[38;5;255m⚡︎/ : ULTRAFAST_MARK;
        try {
          session = await TmuxSession.create({
            cmd: `"${FX_BIN}" --${mode}`,
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env,
            width: 100,
            height: 24,
          });
          const full = `gpt-6-astra ⚡︎${mode}`;
          await session.waitForText(full, TIMEOUT);
          expect(boltStyle.test(await session.capturePaneEscapes())).toBe(!noColor);
          await session.resizeWindow(noColor ? 19 : 20, 24, 0);
          const compact = noColor ? mode[0].toUpperCase() : "⚡︎";
          await session.waitForPane((pane) => pane.split("\n").some((line) => line.trimEnd() === `ask · gpt-6-astra ${compact}`), TIMEOUT);
          expect(boltStyle.test(await session.capturePaneEscapes())).toBe(!noColor);
          await session.resizeWindow(100, 24, 0);
          await session.waitForText(full, TIMEOUT);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          await session.kill();
          session = null;

          for (const width of [100, 56]) {
            session = await TmuxSession.create({
              cmd: `"${FX_BIN}" ask --${mode} --no-save 'Show the speed header.'`,
              cwd: root.workspace,
              isolated: true,
              stderrPath,
              env,
              width,
              height: 24,
              remainOnExit: true,
            });
            await session.waitForPane(() => session?.paneStatus().dead === true, TIMEOUT);
            expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
            const text = await session.captureFullScrollback();
            if (width === 100) expect(text).toContain(`openai/${full}`);
            // The narrow header wraps where the build label's length puts it,
            // even inside a word, so it is compared without its line breaks.
            else expect(text.replace(/\s+/g, "")).toContain(`openai/${full}`.replace(/\s+/g, ""));
            expect(text).toContain("Speed check complete.");
            expect(boltStyle.test(await session.captureFullScrollbackEscapes())).toBe(!noColor);
            expect(readFileSync(stderrPath, "utf8")).toBe("");
            await session.kill();
            session = null;
          }
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    }, 2 * TIMEOUT);

    test(
      "interactive TUI subagent with a worker profile model succeeds without ultrafast unavailable when main uses ultrafast",
      async () => {
        const root = createIsolatedRoot();
        mkdirSync(join(root.home, ".fx", "agents", "worker"), { recursive: true, mode: 0o700 });
        writeFileSync(
          join(root.home, ".fx", "agents", "worker", "profile.json"),
          `${JSON.stringify({ description: "Worker profile", model: NEON_MODEL })}\n`,
        );
        const isWorkerChild = (body: string) =>
          (body.includes("tui-worker-marker") || body.includes("Follow-up directly in verify.")) &&
          !body.includes("tui_worker_1");
        const gateway = startDynamicFakeGateway(async (body) => {
          if (isWorkerChild(body)) {
            if (body.includes("Follow-up directly in verify.")) {
              return finishWithServiceTier("TUI_WORKER_FOLLOWUP", "standard");
            }
            return finishWithServiceTier("TUI_WORKER_COMPLETED", "standard");
          }
          if (latestUserIsReport(body)) {
            return finishWithServiceTier("TUI_PARENT_SAW_WORKER_REPORT", "ultrafast");
          }
          if (body.includes("tui_worker_1")) {
            return finishWithServiceTier("TUI_PARENT_WAITING", "ultrafast");
          }
          return fakeGatewayToolCall("tui_worker_1", "subagent", {
            request: {
              action: "message",
              agent: "verify",
              profile: "worker",
              message: "tui-worker-marker",
            },
          });
        }, { models: [ultrafastCatalogModel(), neonCatalogModel()] });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cmd: `"${FX_BIN}" --full-access --ultrafast`,
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { COLORTERM: "truecolor" }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);
          await session.sendText("Run verify worker.");
          await session.waitForText("TUI_PARENT_SAW_WORKER_REPORT", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);
          const mainScrollback = await session.captureFullScrollback();
          expect(mainScrollback).not.toContain("ultrafast unavailable");
          expect(mainScrollback).not.toContain("Request failed");

          // Open the Agents list, verify the worker row is not failed, switch into it,
          // check its transcript, and send a follow-up directly on the subagent screen.
          await session.sendText("/agents");
          await session.waitForPane((pane) => pane.includes("Agents 2") && pane.includes("verify") && pane.includes("worker"), TIMEOUT);
          const agentsPane = await session.capturePane();
          expect(agentsPane).not.toContain("failed");
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForText("TUI_WORKER_COMPLETED", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);
          const workerScrollback = await session.captureFullScrollback();
          expect(workerScrollback).not.toContain("ultrafast unavailable");
          expect(workerScrollback).not.toContain("Request failed");

          await session.sendText("Follow-up directly in verify.");
          await session.waitForText("TUI_WORKER_FOLLOWUP", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);
          const workerAfterFollowup = await session.captureFullScrollback();
          expect(workerAfterFollowup).not.toContain("ultrafast unavailable");
          expect(workerAfterFollowup).not.toContain("Request failed");

          const childRequests = gateway.requests.filter(({ body }) => isWorkerChild(body));
          expect(childRequests).toHaveLength(2);
          for (const req of childRequests) {
            expect(req.headers.get("ai-language-model-id")).toBe(NEON_MODEL);
            expectStandardRequest(req.body);
          }
          const parentRequests = gateway.requests.filter(({ body }) => !isWorkerChild(body));
          expect(parentRequests.length).toBeGreaterThanOrEqual(2);
          for (const { body } of parentRequests) expectUltrafastRequest(body);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
    test(
      "interactive launch flags override environment and profile without persisting the override",
      async () => {
        for (const scenario of [
          { flag: "--ultrafast", profile: false, env: "0", ultrafast: true },
          { flag: "--no-ultrafast", profile: true, env: "1", ultrafast: false },
        ]) {
          const root = createIsolatedRoot({ ultrafast_mode: scenario.profile });
          const gateway = startFakeGateway(
            [finishWithServiceTier("interactive launch response", scenario.ultrafast ? "ultrafast" : "standard")],
            { models: [ultrafastCatalogModel()] },
          );
          const stderrPath = join(root.root, "stderr.txt");
          let session: TmuxSession | null = null;
          try {
            session = await TmuxSession.create({
              cmd: `"${FX_BIN}" ${scenario.flag}`,
              cwd: root.workspace,
              isolated: true,
              stderrPath,
              env: fakeGatewayEnv(root, gateway, { FX_ULTRAFAST: scenario.env, COLORTERM: "truecolor" }),
            });
            await session.waitForComposer(TIMEOUT);
            await waitForGatewayModelCatalog(gateway);
            await session.sendText("/ultrafast status");
            await session.waitForText(`requested: ${scenario.ultrafast ? "on" : "off"}`, TIMEOUT);
            expect(gateway.requests).toEqual([]);
            // The prompt doesn't contain the reply, so the wait can't match the typed text.
            await session.sendText("Answer the launch check.");
            await session.waitForText("interactive launch response", TIMEOUT);
            await session.waitForStableComposer(TIMEOUT);
            expect((await session.capturePaneEscapes()).includes("\x1b[38;2;255;204;0m⚡︎")).toBe(scenario.ultrafast);
            expect(await session.captureFullScrollback()).toContain("interactive launch response");
            expect(gateway.requests).toHaveLength(1);
            if (scenario.ultrafast) expectUltrafastRequest(gateway.requests[0]!.body);
            else expectStandardRequest(gateway.requests[0]!.body);
            expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
              .toMatchObject({ ultrafast_mode: scenario.profile });
            expect(session.paneStatus()).toEqual({ dead: false, status: null });
            await session.sendText("/quit");
            await session.waitForSessionEnd(TIMEOUT);
            expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
            expect(readFileSync(stderrPath, "utf8")).toBe("");
          } finally {
            if (session) await session.kill();
            gateway.stop();
            rmSync(root.root, { recursive: true, force: true });
          }
        }
      },
      TIMEOUT,
    );

    test(
      "the Settings Ultrafast row persists across restart and serializes the next prompt",
      async () => {
        const root = createIsolatedRoot({ ultrafast_mode: false, models: { gateway: ULTRA_MODEL } });
        const gateway = startFakeGateway(
          [
            finishWithServiceTier("Settings enabled Ultra", "ultrafast"),
            finishWithServiceTier("Settings restored Ultra", "ultrafast"),
            fakeGatewayFinalText("Settings disabled Ultra"),
          ],
          { models: [ultrafastCatalogModel()] },
        );
        const stderrPath = join(root.root, "stderr.txt");
        const env = fakeGatewayEnv(root, gateway, { FX_MODEL: undefined });
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({ cwd: root.workspace, isolated: true, stderrPath, env });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);
          await session.sendText("/settings");
          await session.waitForText("←→ change", TIMEOUT);
          await session.sendLiteral("ultra");
          await session.waitForPane((pane) => /Ultrafast mode\s+off\s+on/.test(pane), TIMEOUT);
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: false });
          expect(gateway.requests).toEqual([]);
          await session.sendKeys("Right");
          await session.waitForPane(
            (pane) => /Ultrafast mode\s+off\s+on/.test(pane) && pane.includes("ultrafast: requested on"),
            TIMEOUT,
          );
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: true });
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"), TIMEOUT);
          await session.sendText("Return the Settings enabled marker.");
          await session.waitForText("Settings enabled Ultra", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);
          expect(gateway.requests).toHaveLength(1);
          expectUltrafastRequest(gateway.requests[0]!.body);
          expect(await session.captureFullScrollback()).toContain("Settings enabled Ultra");
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
          await session.kill();
          session = null;

          session = await TmuxSession.create({ cwd: root.workspace, isolated: true, stderrPath, env });
          await session.waitForComposer(TIMEOUT);
          await session.sendText("Return the Settings restored marker.");
          await session.waitForText("Settings restored Ultra", TIMEOUT);
          await session.waitForStableComposer(TIMEOUT);
          expect(gateway.requests).toHaveLength(2);
          expectUltrafastRequest(gateway.requests[1]!.body);
          await session.sendText("/settings");
          await session.waitForText("←→ change", TIMEOUT);
          await session.sendLiteral("ultra");
          await session.waitForPane((pane) => /Ultrafast mode\s+off\s+on/.test(pane), TIMEOUT);
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: true });
          await session.sendKeys("Left");
          await session.waitForPane(
            (pane) => /Ultrafast mode\s+off\s+on/.test(pane) && pane.includes("ultrafast: requested off"),
            TIMEOUT,
          );
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: false });
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"), TIMEOUT);
          await session.sendText("Return the Settings disabled marker.");
          await session.waitForReplyAndTurnEnd("Settings disabled Ultra", TIMEOUT);
          const settled = await session.waitForStableComposer(TIMEOUT);
          expect(settled).not.toContain("⚡︎");
          expect(await session.captureFullScrollback()).toContain("Settings disabled Ultra");
          expect(gateway.requests).toHaveLength(3);
          expectStandardRequest(gateway.requests[2]!.body);
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test.each(["dark", "light"] as const)(
      "the actual model picker selects Ultrafast, persists it, and shows vivid yellow in %s mode",
      async (theme) => {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway(
          [finishWithServiceTier("marker selection response", "ultrafast")],
          { models: [ultrafastCatalogModel()] },
        );
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_THEME: theme, COLORTERM: "truecolor" }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);
          await session.sendKeys("C-p");
          const catalog = await session.waitForPane(
            (pane) => /^models\s/m.test(pane) && pane.includes(ULTRA_MODEL),
            TIMEOUT,
          );
          expect(catalog).toContain(ULTRA_MODEL);
          expect(menuRow(await session.capturePaneEscapes(), ULTRA_MODEL)).toMatch(ULTRAFAST_MARK);
          await session.sendKeys("Enter");
          await session.waitForPane(
            (pane) => composerContains(pane, `/model ${ULTRA_MODEL}`) && pane.includes("xhigh"),
            TIMEOUT,
          );
          await session.sendLiteral("xhigh");
          await session.sendKeys("Enter");
          await session.waitForPane(
            (pane) => composerContains(pane, `/model ${ULTRA_MODEL} xhigh`) && pane.includes("ultrafast"),
            TIMEOUT,
          );
          await session.sendLiteral("ultrafast");
          await session.sendKeys("Enter");
          const switched = `Switched to ${ULTRA_MODEL} (effort: xhigh, speed: ultrafast)`;
          await session.waitForText(switched, TIMEOUT);
          await session.waitForText("gpt-6-astra · xhigh ⚡︎ultrafast", TIMEOUT);
          expect(await session.capturePaneEscapes()).toContain("\x1b[38;2;255;204;0m⚡︎");
          expect((await session.captureFullScrollback()).replace(/\s+/g, " ")).toContain(switched);
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: true, models: { gateway: ULTRA_MODEL }, effort: "xhigh" });
          expect(gateway.requests).toEqual([]);
          await session.sendText("Return the model picker marker.");
          await session.waitForReplyAndTurnEnd("marker selection response", TIMEOUT);
          expect(gateway.requests).toHaveLength(1);
          expectUltrafastRequest(gateway.requests[0]!.body);
          await session.sendText("/ultrafast off");
          await session.waitForText("requested off", TIMEOUT);
          expect(await session.capturePane()).not.toContain("⚡︎");
          await session.sendText(`/model ${ULTRA_MODEL} high fast`);
          await session.waitForText(`Switched to ${ULTRA_MODEL} (effort: high, speed: fast)`, TIMEOUT);
          const pane = await session.capturePane();
          expect(pane).toContain("gpt-6-astra · high ⚡︎fast");
          expect(await session.capturePaneEscapes()).not.toContain("\x1b[38;2;255;204;0m⚡︎");
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          expect(gateway.requests).toHaveLength(1);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "on, off, and status use the live slash command and persist the request",
      async () => {
        // The saved model, not FX_MODEL: a run's model keeps the change to the run.
        const root = createIsolatedRoot({ models: { gateway: ULTRA_MODEL } });
        const gateway = startFakeGateway([], { models: [ultrafastCatalogModel()] });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendText("/ultrafast");
          await session.waitForText("requested: off", TIMEOUT);
          await session.sendText("/ultrafast on");
          await session.waitForText("requested on", TIMEOUT);
          await session.sendText("/ultrafast status");
          await session.waitForText("requested: on", TIMEOUT);
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: true });

          await session.sendText("/ultrafast off");
          await session.waitForText("requested off", TIMEOUT);
          expect(JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8")))
            .toMatchObject({ ultrafast_mode: false });
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          expect(gateway.requests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "status shows a saved request on a model without Ultrafast until it is turned off",
      async () => {
        const root = createIsolatedRoot({ ultrafast_mode: true, models: { gateway: NEON_MODEL } });
        const gateway = startFakeGateway([], { models: [neonCatalogModel(), ultrafastCatalogModel()] });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendText("/ultrafast status");
          await session.waitForText("ultrafast: requested: on", TIMEOUT);
          await session.sendText("/ultrafast on");
          await session.waitForText("ultrafast: requested on", TIMEOUT);
          expect(await session.captureFullScrollback()).not.toContain("does not come with");
          await session.sendText("/ultrafast off");
          await session.waitForText("ultrafast: requested off", TIMEOUT);
          await session.sendText("/ultrafast");
          await session.waitForText("» ultrafast: This model does not come with an Ultrafast mode.", TIMEOUT);
          expect(gateway.requests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "a catalog entry with the tier off the openai/ route cannot turn Ultrafast on",
      async () => {
        const offRouteModel = "partner/gpt-6-astra";
        const root = createIsolatedRoot({ models: { gateway: offRouteModel } });
        const settingsPath = join(root.home, ".fx", "settings.json");
        const settingsBefore = readFileSync(settingsPath, "utf8");
        const gateway = startFakeGateway([], { models: [{ ...ultrafastCatalogModel(), id: offRouteModel }] });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendText("/ultrafast on");
          await session.waitForText("» ultrafast: This model does not come with an Ultrafast mode.", TIMEOUT);
          await session.sendText("/ultrafast status");
          await session.waitForPane(
            (pane) => (pane.match(/does not come with an Ultrafast mode/g) ?? []).length === 2,
            TIMEOUT,
          );
          const scrollback = await session.captureFullScrollback();
          expect(scrollback).not.toContain("requested on");
          expect(scrollback).not.toContain("requested: on");
          expect(await session.capturePane()).not.toContain("⚡︎");
          expect(readFileSync(settingsPath, "utf8")).toBe(settingsBefore);
          expect(gateway.requests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "an OpenAI model whose catalog did not load is never called a model without Ultrafast",
      async () => {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway([], { models: () => new Response("catalog down", { status: 500 }) });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendText("/ultrafast status");
          await session.waitForText("ultrafast: requested: off", TIMEOUT);
          await session.sendText("/ultrafast on");
          await session.waitForPane(
            (pane) => /Ultrafast availability for this model is still loading|fx cannot confirm that this model has an Ultrafast mode/.test(normalizeTerminalWhitespace(pane)),
            TIMEOUT,
          );
          expect(await session.captureFullScrollback()).not.toContain("does not come with");
          expect(gateway.requests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "/ultrafast under FX_MODEL changes the run without saving it",
      async () => {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway([], { models: [ultrafastCatalogModel()] });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendText("/ultrafast on");
          await session.waitForText("requested on", TIMEOUT);
          await session.sendText("/ultrafast status");
          await session.waitForText("requested: on", TIMEOUT);
          // Ultrafast is saved with its model, so neither outlives this run.
          const settings = JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8"));
          expect(settings).not.toHaveProperty("ultrafast_mode");
          expect(settings).not.toHaveProperty("models");
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "a provider response that does not confirm Ultrafast uses the exact operational notice",
      async () => {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway(
          [finishWithServiceTier("downgraded answer", "standard")],
          { models: [ultrafastCatalogModel()] },
        );
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            width: 40,
            height: 20,
            minimumHistoryLines: 320,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_ULTRAFAST: "1" }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);
          await session.sendText("Return the downgrade sentinel.");
          await session.waitForReplyAndTurnEnd("downgraded answer", TIMEOUT);
          const scrollback = normalizeTerminalWhitespace(
            await session.captureFullScrollback(),
          );
          expect(scrollback).toContain(
            "Ultrafast was requested, but Gateway did not confirm it was served; this response may have used a standard or lower tier.",
          );
          await session.sendText("/ultrafast status");
          await session.waitForText("requested: on", TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          expect(gateway.requests).toHaveLength(1);
          expectUltrafastRequest(gateway.requests[0]!.body);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "an unconfirmed Ultrafast notice shows on a line of its own after the answer it is about",
      async () => {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway(
          [finishWithServiceTier("Here is the downgraded answer", "standard")],
          { models: [ultrafastCatalogModel()] },
        );
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            width: 40,
            height: 20,
            minimumHistoryLines: 320,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_ULTRAFAST: "1" }),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);
          await session.sendText("Return the downgrade sentinel.");
          await session.waitForReplyAndTurnEnd("downgraded answer", TIMEOUT);
          // The reply's last line is held until the stream's flush, and
          // the notice waits for it.
          const lines = (await session.captureFullScrollback()).split("\n");
          const answerRow = lines.findIndex((line) => line.includes("Here is the downgraded answer"));
          const noticeRow = lines.findIndex((line) => line.includes("Ultrafast was requested"));
          expect(answerRow).toBeGreaterThanOrEqual(0);
          expect(noticeRow).toBeGreaterThan(answerRow);
          expect(lines[answerRow]).not.toContain("Ultrafast");
          await session.sendText("/ultrafast status");
          await session.waitForText("requested: on", TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          expect(gateway.requests).toHaveLength(1);
          expectUltrafastRequest(gateway.requests[0]!.body);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  });

  describe.skipIf(TMUX_SKIP)("interactive /model badge and /fast availability", () => {
    test(
      "the /model menu shows Ultrafast only on the openai/ route, not on an off-route entry with the tier",
      async () => {
        const offRoute = "partner/gpt-6-astra";
        const root = createIsolatedRoot();
        const gateway = startFakeGateway([], {
          models: [ultrafastCatalogModel(), { ...ultrafastCatalogModel(), id: offRoute }],
        });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendKeys("C-p");
          const menu = await session.waitForPane(
            (pane) => menuRow(pane, offRoute) !== "" && menuRow(pane, ULTRA_MODEL).includes("⚡︎"),
            TIMEOUT,
          );
          const escapes = await session.capturePaneEscapes();
          expect(menuRow(escapes, ULTRA_MODEL)).toMatch(ULTRAFAST_MARK);
          expect(menuRow(escapes, offRoute)).not.toMatch(ULTRAFAST_YELLOW);
          expect(menuRow(menu, offRoute)).not.toContain("Ultrafast");
          await session.sendKeys("Escape");
          await session.waitForPane(
            (current) => hasEmptyComposer(current) && !current.includes("tab provider"),
            TIMEOUT,
          );
          expect(gateway.requests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "/fast on for a model the catalog does not list says still loading while the catalog is held open",
      async () => {
        const root = createIsolatedRoot();
        let releaseCatalog: () => void = () => {};
        const catalogHeld = new Promise<void>((resolve) => {
          releaseCatalog = resolve;
        });
        const gateway = startFakeGateway([], {
          models: async () => {
            await catalogHeld;
            return [neonCatalogModel()];
          },
        });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await session.sendText("/fast on");
          await session.waitForPane(
            (pane) => normalizeTerminalWhitespace(pane).includes(
              "Fast mode availability for this model is still loading; try /fast again in a moment.",
            ),
            TIMEOUT,
          );
          expect(gateway.requests).toEqual([]);
          releaseCatalog();
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          releaseCatalog();
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );

    test(
      "/fast on for a model the catalog never lists says fx cannot confirm it once the catalog fails with HTTP 500",
      async () => {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway([], { models: () => new Response("catalog down", { status: 500 }) });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForGatewayModelCatalog(gateway);

          await fastOnUntilNotice(session, CANNOT_CONFIRM_FAST);
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          expect(gateway.requests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  });
});

const UNLISTED_CODEX_MODEL = "test-unlisted-codex-model";
const UNLISTED_GROK_MODEL = "test-unlisted-grok-model";
const GOOGLE_FAST_MODEL = "gemini-4-hydrogen";
const GOOGLE_TEST_API_KEY = "AIza-fake-gemini-key-for-fast-e2e";
const NOT_LISTED_FAST_WAIT = "Fast mode availability for this model is still loading; try /fast again in a moment.";
const NO_FAST_MODE = "This model does not come with a fast mode.";

type SubscriptionProvider = "codex" | "grok";

type SubscriptionGateway = {
  catalogRequests: string[];
  chatRequests: string[];
  env: Record<string, string>;
  stop(): void;
};

function chatGptAccessToken(accountId: string): string {
  const payload = Buffer.from(JSON.stringify({
    "https://api.openai.com/auth": { chatgpt_account_id: accountId },
  })).toString("base64url");
  return `header.${payload}.signature`;
}

/** A saved login that is valid for an hour, so fx never refreshes it during the test. */
function writeSubscriptionLogin(root: IsolatedRoot, provider: SubscriptionProvider) {
  const expiresAtMs = Date.now() + 60 * 60 * 1000;
  const login = provider === "codex"
    ? {
      version: 1,
      access_token: chatGptAccessToken("acct_fast_e2e"),
      refresh_token: "chatgpt-refresh",
      expires_at_ms: expiresAtMs,
      account_id: "acct_fast_e2e",
    }
    : {
      version: 1,
      access_token: "grok-fast-e2e-access",
      refresh_token: "grok-refresh",
      expires_at_ms: expiresAtMs,
      account_id: "acct_grok_fast_e2e",
    };
  const authPath = join(root.home, ".fx", provider === "codex" ? "chatgpt-auth.json" : "grok-auth.json");
  writeFileSync(authPath, `${JSON.stringify(login)}\n`, { mode: 0o600 });
}

/** The models body a catalog answers with when it lists nothing. */
function emptySubscriptionCatalog(provider: SubscriptionProvider): Response {
  return Response.json(provider === "codex" ? { models: [] } : { data: [] });
}

/**
 * A fake Codex or Grok subscription. Its model catalog answers with `catalog`, the sign-in and
 * model endpoints answer locally, and any other request is a chat request, which these tests
 * must never send.
 */
function startSubscriptionGateway(
  provider: SubscriptionProvider,
  model: string,
  catalog: () => Response | Promise<Response>,
): SubscriptionGateway {
  const catalogRequests: string[] = [];
  const chatRequests: string[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/models") {
        catalogRequests.push(path);
        return catalog();
      }
      if (path === "/modalities") return Response.json({ models: [] });
      if (path === "/token") {
        return Response.json({ access_token: "refreshed-fast-e2e", refresh_token: "refresh-next", expires_in: 3600 });
      }
      if (path === "/userinfo") return Response.json({ sub: "acct_grok_fast_e2e" });
      chatRequests.push(path);
      return new Response("unexpected request", { status: 500 });
    },
  });
  const base = `http://127.0.0.1:${server.port}`;
  const env = provider === "codex"
    ? {
      FX_PROVIDER: "codex",
      FX_MODEL: model,
      FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${base}/responses`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/models`,
      FX_TEST_CHATGPT_TOKEN_URL: `${base}/token`,
    }
    : {
      FX_PROVIDER: "grok",
      FX_MODEL: model,
      FX_TEST_XAI_GROK_RESPONSES_URL: `${base}/responses`,
      FX_TEST_XAI_GROK_MODELS_URL: `${base}/models`,
      FX_TEST_XAI_GROK_MODALITIES_URL: `${base}/modalities`,
      FX_TEST_GROK_TOKEN_URL: `${base}/token`,
      FX_TEST_GROK_USERINFO_URL: `${base}/userinfo`,
    };
  return { catalogRequests, chatRequests, env, stop: () => server.stop(true) };
}

async function waitForCatalogRequest(gateway: SubscriptionGateway): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (gateway.catalogRequests.length > 0) return;
    await Bun.sleep(25);
  }
  throw new Error("Timed out waiting for the fake subscription model catalog");
}

function subscriptionEnv(root: IsolatedRoot, gateway: SubscriptionGateway) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_FAST: undefined,
    FX_ULTRAFAST: undefined,
    FX_PERMISSION_MODE: undefined,
    FX_FIRST_CALL_TOOL_CHOICE: undefined,
    ...gateway.env,
  };
}

describe.skipIf(TMUX_SKIP)("interactive /fast for Codex, Grok, and Google catalogs", () => {
  for (const provider of ["codex", "grok"] as const) {
    const model = provider === "codex" ? UNLISTED_CODEX_MODEL : UNLISTED_GROK_MODEL;

    test(
      `${provider}: /fast on for a model the catalog does not list says still loading while the catalog is held open`,
      async () => {
        const root = createIsolatedRoot();
        writeSubscriptionLogin(root, provider);
        let releaseCatalog: () => void = () => {};
        const catalogHeld = new Promise<void>((resolve) => {
          releaseCatalog = resolve;
        });
        const gateway = startSubscriptionGateway(provider, model, async () => {
          await catalogHeld;
          return emptySubscriptionCatalog(provider);
        });
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: subscriptionEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForCatalogRequest(gateway);

          await session.sendText("/fast on");
          await session.waitForPane(
            (pane) => normalizeTerminalWhitespace(pane).includes(NOT_LISTED_FAST_WAIT),
            TIMEOUT,
          );
          expect(gateway.chatRequests).toEqual([]);
          releaseCatalog();
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          releaseCatalog();
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      60_000,
    );

    test(
      `${provider}: /fast on for a model the catalog never lists says fx cannot confirm it once the catalog fails with HTTP 500`,
      async () => {
        const root = createIsolatedRoot();
        writeSubscriptionLogin(root, provider);
        const gateway = startSubscriptionGateway(provider, model, () => new Response("catalog down", { status: 500 }));
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          session = await TmuxSession.create({
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: subscriptionEnv(root, gateway),
          });
          await session.waitForComposer(TIMEOUT);
          await waitForCatalogRequest(gateway);

          await fastOnUntilNotice(session, CANNOT_CONFIRM_FAST);
          expect(session.paneStatus()).toEqual({ dead: false, status: null });
          expect(gateway.chatRequests).toEqual([]);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      60_000,
    );
  }

  test(
    "google: /fast on for a model with no fast mode says it does not come with one, with a Gemini API key",
    async () => {
      const root = createIsolatedRoot();
      const chatRequests: string[] = [];
      const google = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        async fetch(request) {
          const path = new URL(request.url).pathname;
          if (request.method === "GET" && path === "/v1beta/models") {
            return Response.json({
              models: [{
                name: `models/${GOOGLE_FAST_MODEL}`,
                displayName: "Gemini 4 Hydrogen",
                supportedGenerationMethods: ["generateContent"],
                thinking: true,
              }],
            });
          }
          chatRequests.push(path);
          return new Response("unexpected request", { status: 500 });
        },
      });
      const stderrPath = join(root.root, "stderr.txt");
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cwd: root.workspace,
          isolated: true,
          stderrPath,
          env: {
            HOME: root.home,
            GEMINI_API_KEY: GOOGLE_TEST_API_KEY,
            FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${google.port}`,
            FX_DISABLE_KEYCHAIN: "1",
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_E2E_DISABLE_DOTENV: "1",
            AI_GATEWAY_API_KEY: undefined,
            VERCEL_OIDC_TOKEN: undefined,
            FX_GATEWAY_BASE_URL: undefined,
            FX_GATEWAY_CHAT_URL: undefined,
            FX_PROVIDER: "google",
            FX_MODEL: GOOGLE_FAST_MODEL,
            FX_FAST: undefined,
            FX_ULTRAFAST: undefined,
          },
        });
        await session.waitForComposer(TIMEOUT);

        await session.sendText("/fast on");
        await session.waitForPane(
          (pane) => normalizeTerminalWhitespace(pane).includes(NO_FAST_MODE),
          TIMEOUT,
        );
        expect(chatRequests).toEqual([]);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        expect(session.paneStatus()).toEqual({ dead: true, status: 0 });
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        google.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    60_000,
  );
});

const FAST_ONLY_MODEL = "provider/fast-lane-model";
const PLAIN_MODEL = "provider/plain-model";

function fastOnlyCatalogModel() {
  return {
    id: FAST_ONLY_MODEL,
    type: "language" as const,
    owned_by: "provider",
    tags: ["tool-use"],
    pricing: { fast: { input: "0.00003", output: "0.00015" } },
  };
}

function plainCatalogModel() {
  return { id: PLAIN_MODEL, type: "language" as const, owned_by: "provider", tags: ["tool-use"] };
}

function speedCatalog() {
  return [ultrafastCatalogModel(), fastOnlyCatalogModel(), plainCatalogModel()];
}

function expectFastRequest(body: string) {
  expectStandardRequest(body);
  const request = JSON.parse(body) as { providerOptions?: { gateway?: { speed?: string } } };
  expect(request.providerOptions?.gateway?.speed).toBe("fast");
}

function expectNoLaneRequest(body: string) {
  expectStandardRequest(body);
  const request = JSON.parse(body) as { providerOptions?: { gateway?: { speed?: string } } };
  expect(request.providerOptions?.gateway?.speed).toBeUndefined();
}

function speedOptions(result: { configOptions?: Array<{ id: string; currentValue?: string }> } | undefined) {
  const options = result?.configOptions ?? [];
  const value = (id: string) => options.find((option) => option.id === id)?.currentValue ?? "absent";
  return { fast: value("fast"), ultrafast: value("ultrafast") };
}

describe("ACP speed options", () => {
  test(
    "lists Fast and Ultrafast only for models that offer them and keeps them exclusive",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("fast answer"), fakeGatewayFinalText("ultra answer"), fakeGatewayFinalText("plain answer")],
        { models: speedCatalog() },
      );
      const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway));
      try {
        await client.request("initialize", { protocolVersion: 1 }, 1);
        const created = await client.request("session/new", { mcpServers: [] }, 2);
        const sessionId = created.result.sessionId as string;
        expect(speedOptions(created.result)).toEqual({ fast: "false", ultrafast: "false" });

        const set = (id: number, configId: string, value: string) =>
          client.request("session/set_config_option", { sessionId, configId, value }, id);
        expect(speedOptions((await set(3, "fast", "true")).result)).toEqual({ fast: "true", ultrafast: "false" });
        await client.prompt(sessionId, "Use Fast.", 4);
        expectFastRequest(gateway.requests[0]!.body);

        expect(speedOptions((await set(5, "ultrafast", "true")).result)).toEqual({ fast: "false", ultrafast: "true" });
        await client.prompt(sessionId, "Use Ultrafast.", 6);
        expectUltrafastRequest(gateway.requests[1]!.body);

        expect(speedOptions((await set(7, "fast", "true")).result)).toEqual({ fast: "true", ultrafast: "false" });
        expect(speedOptions((await set(8, "model", FAST_ONLY_MODEL)).result)).toEqual({ fast: "true", ultrafast: "absent" });
        expect(speedOptions((await set(9, "model", PLAIN_MODEL)).result)).toEqual({ fast: "absent", ultrafast: "absent" });
        await client.prompt(sessionId, "Plain model.", 10);
        expectNoLaneRequest(gateway.requests[2]!.body);
        expect(speedOptions((await set(11, "model", FAST_ONLY_MODEL)).result)).toEqual({ fast: "false", ultrafast: "absent" });
        expect(gateway.requests).toHaveLength(3);
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "rejects unsupported lanes and unknown config ids without changing the session",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("standard answer")], { models: speedCatalog() });
      const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway, { FX_MODEL: PLAIN_MODEL }));
      try {
        const sessionId = await startAcpSession(client);
        const fast = await client.request("session/set_config_option", { sessionId, configId: "fast", value: "true" }, 3);
        expect(fast.error).toMatchObject({
          code: -32602,
          data: { code: "LIBFX_MODEL_UNSUPPORTED_FAST", model: PLAIN_MODEL, capability: "fast" },
        });
        const off = await client.request("session/set_config_option", { sessionId, configId: "fast", value: "false" }, 4);
        expect(off.error).toBeUndefined();
        const unknown = await client.request("session/set_config_option", { sessionId, configId: "speed", value: "fast" }, 5);
        expect(unknown.error).toMatchObject({ code: -32602, message: "Unknown config option" });
        const invalid = await client.request("session/set_config_option", { sessionId, configId: "fast", value: "on" }, 6);
        expect(invalid.error).toMatchObject({ code: -32602 });
        expect(gateway.requests).toEqual([]);
        await client.prompt(sessionId, "Still standard.", 7);
        expectNoLaneRequest(gateway.requests[0]!.body);
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "turns Ultrafast off when switching to a model without it so the next prompt runs",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([fakeGatewayFinalText("plain after ultra")], { models: speedCatalog() });
      const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway));
      try {
        const sessionId = await startAcpSession(client);
        const set = (id: number, configId: string, value: string) =>
          client.request("session/set_config_option", { sessionId, configId, value }, id);
        expect((await set(3, "ultrafast", "true")).error).toBeUndefined();
        expect(speedOptions((await set(4, "model", PLAIN_MODEL)).result)).toEqual({ fast: "absent", ultrafast: "absent" });
        await client.prompt(sessionId, "Run on the plain model.", 5);
        expectNoLaneRequest(gateway.requests[0]!.body);
        expect(speedOptions((await set(6, "model", ULTRA_MODEL)).result)).toEqual({ fast: "false", ultrafast: "false" });
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "saves Fast across resume",
    async () => {
      const root = createIsolatedRoot({ models: { gateway: FAST_ONLY_MODEL } });
      const gateway = startFakeGateway(
        [fakeGatewayFinalText("saved fast"), fakeGatewayFinalText("resumed fast"), fakeGatewayFinalText("resumed standard")],
        { models: speedCatalog() },
      );
      const env = fakeGatewayEnv(root, gateway, { FX_MODEL: undefined });
      let client = AcpClient.create(root.workspace, env);
      try {
        const sessionId = await startAcpSession(client);
        const enabled = await client.request("session/set_config_option", { sessionId, configId: "fast", value: "true" }, 3);
        expect(speedOptions(enabled.result)).toEqual({ fast: "true", ultrafast: "absent" });
        await client.prompt(sessionId, "Save Fast.", 4);
        expectFastRequest(gateway.requests[0]!.body);
        await client.close();

        client = AcpClient.create(root.workspace, env);
        expect((await client.request("initialize", { protocolVersion: 1 }, 1)).error).toBeUndefined();
        const resumed = await client.request("session/resume", { sessionId, mcpServers: [] }, 2);
        expect(speedOptions(resumed.result)).toEqual({ fast: "true", ultrafast: "absent" });
        await client.prompt(sessionId, "Resume Fast.", 3);
        expectFastRequest(gateway.requests[1]!.body);
        const disabled = await client.request("session/set_config_option", { sessionId, configId: "fast", value: "false" }, 4);
        expect(disabled.error).toBeUndefined();
        await client.close();

        client = AcpClient.create(root.workspace, env);
        expect((await client.request("initialize", { protocolVersion: 1 }, 1)).error).toBeUndefined();
        const standard = await client.request("session/resume", { sessionId, mcpServers: [] }, 2);
        expect(speedOptions(standard.result)).toEqual({ fast: "false", ultrafast: "absent" });
        await client.prompt(sessionId, "Resume standard.", 3);
        expectNoLaneRequest(gateway.requests[2]!.body);
      } finally {
        try {
          await client.close();
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );
  // Fast and ultrafast never run together, and a value from the environment
  // is not the person's choice, so a session never saves it.
  test(
    "a loaded session never runs Fast and Ultrafast together, and a new one does not save FX_ULTRAFAST's effect",
    async () => {
      const speedOf = (body: string) => {
        const options = JSON.parse(body).providerOptions;
        return options?.openai?.serviceTier ?? options?.gateway?.speed ?? "standard";
      };
      const savedFast = (home: string, id: string) =>
        (endedLogLines(home, id) as any[]).filter((line) => line.kind === "set" && line.key === "prefs").at(-1)?.value?.fast_mode;
      type Case = { name: string; settings: Record<string, unknown>; create: "acp" | "ask"; createEnv: Record<string, string>; loadEnv: Record<string, string>; loadArgs?: string[]; saved: boolean; loaded: { fast: string; ultrafast: string }; afterOff: string };
      const cases: Case[] = [
        // A session saved with Fast, loaded under FX_ULTRAFAST: ultrafast wins.
        { name: "saved fast, loaded with FX_ULTRAFAST=1", settings: { fast_mode: true }, create: "acp", createEnv: {}, loadEnv: { FX_ULTRAFAST: "1" }, saved: true, loaded: { fast: "false", ultrafast: "true" }, afterOff: "standard" },
        // A session saved with both on, as fx ask saves settings that name both.
        { name: "saved with both on, loaded with no environment", settings: { fast_mode: true, ultrafast_mode: true }, create: "ask", createEnv: {}, loadEnv: {}, saved: true, loaded: { fast: "false", ultrafast: "true" }, afterOff: "standard" },
        // A new session under FX_ULTRAFAST saves the settings' fast mode.
        { name: "made with FX_ULTRAFAST=1, loaded with no environment", settings: { fast_mode: true }, create: "acp", createEnv: { FX_ULTRAFAST: "1" }, loadEnv: {}, saved: true, loaded: { fast: "true", ultrafast: "false" }, afterOff: "fast" },
        // A load keeps its saved fast mode over `--fast`, as it does today;
        // `--fast` still turns ultrafast off.
        { name: "saved ultrafast, loaded under fx acp --fast", settings: { ultrafast_mode: true }, create: "ask", createEnv: {}, loadEnv: {}, loadArgs: ["--fast"], saved: false, loaded: { fast: "false", ultrafast: "false" }, afterOff: "standard" },
      ];
      const results: Record<string, unknown> = {};
      const expected: Record<string, unknown> = {};
      for (const testCase of cases) {
        const root = createIsolatedRoot({ ...testCase.settings, models: { gateway: ULTRA_MODEL } });
        const gateway = startFakeGateway(
          [fakeGatewayFinalText("made"), fakeGatewayFinalText("loaded")],
          { models: speedCatalog() },
        );
        try {
          let sessionId: string;
          if (testCase.create === "ask") {
            const made = await runFx(["ask", "--auto", "--json", "Make the session."], {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, ...testCase.createEnv }),
              timeoutMs: TIMEOUT,
            });
            expect(made.code, made.stderr).toBe(0);
            sessionId = JSON.parse(made.stdout).session_id as string;
          } else {
            const maker = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, ...testCase.createEnv }));
            try {
              await maker.request("initialize", { protocolVersion: 1 }, 1);
              const created = await maker.request("session/new", { mcpServers: [] }, 2);
              expect(created.error, JSON.stringify(created)).toBeUndefined();
              sessionId = created.result.sessionId as string;
              await maker.prompt(sessionId, "Make the session.", 3);
            } finally {
              await maker.close();
            }
          }
          const saved = savedFast(root.home, sessionId);
          const loader = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, ...testCase.loadEnv }), testCase.loadArgs ?? []);
          try {
            await loader.request("initialize", { protocolVersion: 1 }, 1);
            const loaded = await loader.request("session/load", { sessionId, cwd: root.workspace, mcpServers: [] }, 2);
            expect(loaded.error, JSON.stringify(loaded)).toBeUndefined();
            const options = speedOptions(loaded.result);
            const off = await loader.request("session/set_config_option", { sessionId, configId: "ultrafast", value: "false" }, 3);
            expect(off.error, JSON.stringify(off)).toBeUndefined();
            const since = gateway.requests.length;
            await loader.prompt(sessionId, "After ultrafast off.", 4);
            results[testCase.name] = { saved, loaded: options, afterOff: gateway.requests.slice(since).map((request) => speedOf(request.body)) };
            expected[testCase.name] = { saved: testCase.saved, loaded: testCase.loaded, afterOff: [testCase.afterOff] };
          } finally {
            await loader.close();
          }
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
      expect(results).toEqual(expected);
    },
    TIMEOUT * 3,
  );
  // A speed change saves one fact, the pair the session runs: its own saved
  // pair made exclusive, as a load runs it, then the change. So turning
  // ultrafast off on a session saved with both on saves both off, and a
  // reload runs standard speed, not fast. FX_ULTRAFAST's effect is never saved.
  test(
    "a speed change saves the pair the session runs, so a reload never brings fast back",
    async () => {
      const speedOf = (body: string) => {
        const options = JSON.parse(body).providerOptions;
        return options?.openai?.serviceTier ?? options?.gateway?.speed ?? "standard";
      };
      const savedPair = (home: string, id: string) => {
        const value = (endedLogLines(home, id) as any[]).filter((line) => line.kind === "set" && line.key === "prefs").at(-1)?.value;
        return { fast: value?.fast_mode === true, ultrafast: value?.ultrafast_mode === true };
      };
      type Case = {
        name: string;
        settings: Record<string, unknown>;
        create: "ask" | "acp --fast";
        loadEnv: Record<string, string>;
        loaded?: { fast: string; ultrafast: string };
        change: { configId: string; value: string };
        saved: { fast: boolean; ultrafast: boolean };
        reloaded: { fast: string; ultrafast: string };
        sent: string;
      };
      const cases: Case[] = [
        { name: "fx ask saved both on, ultrafast off", settings: { fast_mode: true, ultrafast_mode: true }, create: "ask", loadEnv: {}, change: { configId: "ultrafast", value: "false" }, saved: { fast: false, ultrafast: false }, reloaded: { fast: "false", ultrafast: "false" }, sent: "standard" },
        { name: "fx acp --fast saved both on, ultrafast off", settings: { ultrafast_mode: true }, create: "acp --fast", loadEnv: {}, change: { configId: "ultrafast", value: "false" }, saved: { fast: false, ultrafast: false }, reloaded: { fast: "false", ultrafast: "false" }, sent: "standard" },
        { name: "fx ask saved both on, fast on", settings: { fast_mode: true, ultrafast_mode: true }, create: "ask", loadEnv: {}, change: { configId: "fast", value: "true" }, saved: { fast: true, ultrafast: false }, reloaded: { fast: "true", ultrafast: "false" }, sent: "fast" },
        // With FX_ULTRAFAST=0 the saved ultrafast does not run, and fast on
        // saves fast alone, so a reload with no environment runs fast.
        { name: "fx ask saved both on, FX_ULTRAFAST=0, fast on", settings: { fast_mode: true, ultrafast_mode: true }, create: "ask", loadEnv: { FX_ULTRAFAST: "0" }, loaded: { fast: "true", ultrafast: "false" }, change: { configId: "fast", value: "true" }, saved: { fast: true, ultrafast: false }, reloaded: { fast: "true", ultrafast: "false" }, sent: "fast" },
        { name: "fx ask saved both on, a model without ultrafast", settings: { fast_mode: true, ultrafast_mode: true }, create: "ask", loadEnv: {}, change: { configId: "model", value: FAST_ONLY_MODEL }, saved: { fast: false, ultrafast: false }, reloaded: { fast: "false", ultrafast: "absent" }, sent: "standard" },
        // FX_ULTRAFAST's effect is not the person's choice: the saved fast stays.
        { name: "saved fast, FX_ULTRAFAST=1, ultrafast off", settings: { fast_mode: true }, create: "ask", loadEnv: { FX_ULTRAFAST: "1" }, change: { configId: "ultrafast", value: "false" }, saved: { fast: true, ultrafast: false }, reloaded: { fast: "true", ultrafast: "false" }, sent: "fast" },
      ];
      // With no FX_PROVIDER, the session's own provider runs, so a model the
      // client picks is saved too.
      const results: Record<string, unknown> = {};
      const expected: Record<string, unknown> = {};
      for (const testCase of cases) {
        const root = createIsolatedRoot({ ...testCase.settings, models: { gateway: ULTRA_MODEL } });
        const gateway = startFakeGateway(
          [fakeGatewayFinalText("made"), fakeGatewayFinalText("reloaded"), fakeGatewayFinalText("spare")],
          { models: speedCatalog() },
        );
        try {
          let sessionId: string;
          if (testCase.create === "ask") {
            const made = await runFx(["ask", "--auto", "--json", "Make the session."], {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined }),
              timeoutMs: TIMEOUT,
            });
            expect(made.code, made.stderr).toBe(0);
            sessionId = JSON.parse(made.stdout).session_id as string;
          } else {
            const maker = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined }), ["--fast"]);
            try {
              await maker.request("initialize", { protocolVersion: 1 }, 1);
              const created = await maker.request("session/new", { mcpServers: [] }, 2);
              expect(created.error, JSON.stringify(created)).toBeUndefined();
              sessionId = created.result.sessionId as string;
              await maker.prompt(sessionId, "Make the session.", 3);
            } finally {
              await maker.close();
            }
          }
          const loader = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined, ...testCase.loadEnv }));
          let loaded: any;
          try {
            await loader.request("initialize", { protocolVersion: 1 }, 1);
            loaded = await loader.request("session/load", { sessionId, cwd: root.workspace, mcpServers: [] }, 2);
            expect(loaded.error, JSON.stringify(loaded)).toBeUndefined();
            const changed = await loader.request("session/set_config_option", { sessionId, ...testCase.change }, 3);
            expect(changed.error, JSON.stringify(changed)).toBeUndefined();
          } finally {
            await loader.close();
          }
          const saved = savedPair(root.home, sessionId);
          const reloader = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, FX_PROVIDER: undefined }));
          try {
            await reloader.request("initialize", { protocolVersion: 1 }, 1);
            const reloaded = await reloader.request("session/load", { sessionId, cwd: root.workspace, mcpServers: [] }, 2);
            expect(reloaded.error, JSON.stringify(reloaded)).toBeUndefined();
            const since = gateway.requests.length;
            await reloader.prompt(sessionId, "After the reload.", 3);
            results[testCase.name] = { loaded: speedOptions(loaded.result), saved, reloaded: speedOptions(reloaded.result), sent: gateway.requests.slice(since).map((request) => speedOf(request.body)) };
            expected[testCase.name] = { loaded: testCase.loaded ?? { fast: "false", ultrafast: "true" }, saved: testCase.saved, reloaded: testCase.reloaded, sent: [testCase.sent] };
          } finally {
            await reloader.close();
          }
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
      expect(results).toEqual(expected);
    },
    TIMEOUT * 6,
  );
});

describe.skipIf(TMUX_SKIP)("terminal resume speeds", () => {
  // A resumed session never runs Fast and Ultrafast together: when both
  // would be on, ultrafast wins, as a fresh launch has it, so `/ultrafast off`
  // lands on standard speed, not fast.
  test(
    "a resumed session never runs Fast and Ultrafast together",
    async () => {
      const cases = [
        { name: "saved fast, resumed with FX_ULTRAFAST=1", settings: { fast_mode: true }, resumeEnv: { FX_ULTRAFAST: "1" } },
        { name: "saved with both on, resumed with no environment", settings: { fast_mode: true, ultrafast_mode: true }, resumeEnv: {} },
      ];
      const speedOf = (body: string) => {
        const options = JSON.parse(body).providerOptions;
        return options?.openai?.serviceTier ?? options?.gateway?.speed ?? "standard";
      };
      const results: Record<string, string[]> = {};
      const expected: Record<string, string[]> = {};
      for (const testCase of cases) {
        const root = createIsolatedRoot({ ...testCase.settings, models: { gateway: ULTRA_MODEL } });
        const gateway = startFakeGateway(
          [fakeGatewayFinalText("MADE_REPLY"), fakeGatewayFinalText("RESUMED_REPLY")],
          { models: speedCatalog() },
        );
        const stderrPath = join(root.root, "stderr.txt");
        let session: TmuxSession | null = null;
        try {
          const made = await runFx(["ask", "--auto", "--json", "Make the session."], {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined }),
            timeoutMs: TIMEOUT,
          });
          expect(made.code, made.stderr).toBe(0);
          const sessionId = JSON.parse(made.stdout).session_id as string;
          session = await TmuxSession.create({
            cmd: `"${FX_BIN}" --resume ${sessionId}`,
            cwd: root.workspace,
            isolated: true,
            stderrPath,
            env: fakeGatewayEnv(root, gateway, { FX_MODEL: undefined, ...testCase.resumeEnv }),
          });
          await session.waitForComposer(TIMEOUT);
          await session.sendText("/ultrafast off");
          await session.waitForText("requested off", TIMEOUT);
          const since = gateway.requests.length;
          await session.sendText("After ultrafast off.");
          await session.waitForReplyAndTurnEnd("RESUMED_REPLY", TIMEOUT);
          results[testCase.name] = gateway.requests.slice(since).map((request) => speedOf(request.body));
          expected[testCase.name] = ["standard"];
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
          session = null;
          expect(readFileSync(stderrPath, "utf8")).toBe("");
        } finally {
          await session?.kill();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
      expect(results).toEqual(expected);
    },
    TIMEOUT * 3,
  );
});
