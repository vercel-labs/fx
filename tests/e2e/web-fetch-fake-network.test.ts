import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { EventEmitter } from "node:events";
import { type ChildProcess } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { makePrivateCa } from "./fixtures/private-ca";
import { waitForPath } from "./fixtures/shared-helpers";
import { FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { LineQueue } from "./line-queue";
import { loadsPreloadedLibraries } from "./preloaded-libraries";
import { savedText } from "./saved-sessions";
import { fakeGatewayTitleDefault, TITLE_GENERATION_MARKER } from "./tmux-helpers";
import { bunSpawnFx, spawnFx } from "./fx-spawn";
import { withoutCallDetails } from "./ask-tool-calls";

const TIMEOUT = 20_000;
const FETCH_URL = "https://example.com/docs";
const OUTER_MODEL = "openai/gpt-5";
const PROVIDER_MODELS = [
  "anthropic/claude-sonnet-4.6",
  "openai/gpt-5",
  "google/gemini-3-flash",
  "xai/grok-4",
] as const;

type GatewayRequest = {
  body: string;
  headers: Headers;
};

type PermissionAction = "allow" | "deny" | null;

function sse(events: object[], done = true) {
  return new Response(
    events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") +
      (done ? "data: [DONE]\n\n" : ""),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function outerToolCalls(calls: Array<{ id: string; name: string; input: object }>) {
  return sse([
    ...calls.map((call) => ({
      type: "tool-call",
      toolCallId: call.id,
      toolName: call.name,
      input: call.input,
    })),
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

function outerWebFetchCall(input: object = { url: FETCH_URL }) {
  return outerToolCalls([{ id: "fetch_outer_1", name: "web_fetch", input }]);
}

function outerText(text: string) {
  return sse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 11 },
        outputTokens: { total: 13 },
      },
    },
  ]);
}

function startFakeGateway(
  responses: Response[] = [outerText("schema advertised")],
  model = OUTER_MODEL,
) {
  const requests: GatewayRequest[] = [];
  const server = Bun.serve({
    port: 0,
    async fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/coding-agent/v1/models") {
        return Response.json({
          data: PROVIDER_MODELS.map((id) => ({
            id,
            type: "language",
            tags: ["tool-use"],
          })),
        });
      }
      if (req.method !== "POST") return new Response("not found", { status: 404 });
      const body = await req.text();
      if (body.includes(TITLE_GENERATION_MARKER)) return fakeGatewayTitleDefault();
      requests.push({ body, headers: req.headers });
      return responses.shift() ?? new Response("unexpected request", { status: 500 });
    },
  });

  return {
    chatUrl: `http://127.0.0.1:${server.port}/v4/ai/language-model`,
    baseUrl: `http://127.0.0.1:${server.port}`,
    model,
    requests,
    stop() {
      server.stop(true);
    },
  };
}

function createIsolatedRoot(args: {
  webFetchPermission?: PermissionAction;
  permission?: Record<string, unknown>;
} = {}) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-web-fetch-e2e-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });

  const permission: Record<string, Record<string, string>> = {};
  if (args.webFetchPermission) {
    permission.web_fetch = { "domain:example.com": args.webFetchPermission };
  }
  const settings = { permission: args.permission ?? permission };
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify(settings));
  return { root, home, workspace: realpathSync(workspace) };
}

function fakeGatewayEnv(
  root: ReturnType<typeof createIsolatedRoot>,
  gateway: ReturnType<typeof startFakeGateway>,
  extra: Record<string, string | undefined> = {},
) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-web-fetch-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: gateway.model,
    ...extra,
  };
}

function parseFxJson(result: Awaited<ReturnType<typeof runFx>>) {
  expect(result.code).toBe(0);
  return JSON.parse(result.stdout.trim()) as {
    output: string;
    session_id: string;
    tool_calls: Array<{
      name: string;
      status: string;
      web_fetch?: {
        url: string;
        bytes: number;
        status: number;
        duration_ms: number;
        cache_hit: boolean;
        artifact: "none" | "stored" | "unavailable";
      };
    }>;
  };
}

function requestJson(request: GatewayRequest) {
  return JSON.parse(request.body) as {
    tools: Array<{
      type: string;
      name: string;
      description: string;
      inputSchema: {
        type: string;
        properties: Record<string, { type: string; description?: string }>;
        required?: string[];
        additionalProperties?: boolean;
      };
    }>;
  };
}

function toolSchema(body: ReturnType<typeof requestJson>, name: string) {
  return body.tools.find((tool) => tool.name === name);
}

function expectWebFetchSchema(request: GatewayRequest) {
  const schema = toolSchema(requestJson(request), "web_fetch");
  expect(schema).toBeDefined();
  expect(schema?.type).toBe("function");
  expect(schema?.inputSchema.type).toBe("object");
  expect(schema?.inputSchema.properties.url.type).toBe("string");
  expect(schema?.inputSchema.properties.prompt).toBeUndefined();
  expect(schema?.inputSchema.required).toEqual(["url"]);
  expect(schema?.inputSchema.additionalProperties).toBe(false);
}

function expectNoFetchProgress(text: string) {
  expect(text).not.toContain("Fetching ");
  expect(text).not.toContain("Converting ");
  expect(text).not.toContain("Extracting ");
}

class AcpClient {
  private buffer = "";
  private queue = new LineQueue();
  private closed = false;
  private activeSessionId: string | null = null;
  private stderrChunks: Buffer[] = [];

  private constructor(private proc: ChildProcess) {
    proc.stdout!.on("data", (chunk: Buffer) => {
      this.buffer += chunk.toString();
      const parts = this.buffer.split("\n");
      this.buffer = parts.pop() ?? "";
      for (const line of parts) {
        if (!line.trim()) continue;
        this.queue.push(line);
      }
    });
    proc.stderr!.on("data", (chunk: Buffer) => {
      this.stderrChunks.push(chunk);
    });
    proc.on("close", () => {
      this.closed = true;
    });
  }

  get stderr(): string {
    return Buffer.concat(this.stderrChunks).toString("utf8");
  }

  endStdin() {
    this.proc.stdin!.end();
  }

  async waitForExit(timeoutMs = TIMEOUT): Promise<number | null> {
    if (this.proc.exitCode !== null) return this.proc.exitCode;
    return await new Promise<number | null>((resolve, reject) => {
      const signal = AbortSignal.timeout(timeoutMs);
      const onAbort = () => reject(new Error(`ACP process did not exit within ${timeoutMs}ms`));
      signal.addEventListener("abort", onAbort, { once: true });
      this.proc.once("close", (code) => {
        signal.removeEventListener("abort", onAbort);
        resolve(code);
      });
    });
  }

  static create(cwd: string, env: Record<string, string | undefined>) {
    const definedEnv = Object.fromEntries(
      Object.entries(fxChildEnv({ NO_COLOR: "1", ...env })).filter(
        (entry): entry is [string, string] => entry[1] !== undefined,
      ),
    );
    return new AcpClient(spawnFx(["acp"], {
      cwd,
      env: definedEnv,
      stdio: ["pipe", "pipe", "pipe"],
    }));
  }

  send(message: object) {
    let outgoing = message as any;
    if (
      this.activeSessionId !== null &&
      [
        "session/prompt",
        "session/cancel",
        "session/set_mode",
        "session/set_config_option",
      ].includes(outgoing.method) &&
      outgoing.params?.sessionId === undefined
    ) {
      outgoing = {
        ...outgoing,
        params: { ...(outgoing.params ?? {}), sessionId: this.activeSessionId },
      };
    }
    this.proc.stdin!.write(`${JSON.stringify(outgoing)}\n`);
  }

  async readLine(timeoutMs = TIMEOUT): Promise<any> {
    const line = await this.queue.next(timeoutMs, () => new Error("ACP read timeout"));
    return JSON.parse(line);
  }

  async request(method: string, params: object, id: number) {
    this.send({ jsonrpc: "2.0", id, method, params });
    let response: any;
    do {
      response = await this.readLine();
    } while (response.id !== id);
    if (
      response.error === undefined &&
      method === "session/new" &&
      typeof response.result?.sessionId === "string"
    ) {
      this.activeSessionId = response.result.sessionId;
    }
    return response;
  }

  async close() {
    if (this.closed) return;
    this.proc.stdin!.end();
    this.proc.kill("SIGTERM");
    await new Promise((resolve) => setTimeout(resolve, 100));
    if (!this.closed) this.proc.kill("SIGKILL");
  }
}

async function startAcpCodeSession(client: AcpClient) {
  await client.request("initialize", { protocolVersion: 1 }, 1);
  await client.request("session/new", { mcpServers: [] }, 2);
  await client.readLine();
  await client.request("session/set_mode", { modeId: "auto" }, 3);
}

async function runAcpPrompt(client: AcpClient, text: string) {
  const id = 10;
  client.send({
    jsonrpc: "2.0",
    id,
    method: "session/prompt",
    params: { prompt: [{ type: "text", text }] },
  });
  const messages: any[] = [];
  while (true) {
    const message = await client.readLine();
    if (message.id === id && message.result) return messages;
    messages.push(message);
  }
}

describe("web_fetch Gateway fixture", () => {
  test(
    "representative providers receive the same strict public web_fetch schema",
    async () => {
      for (const model of PROVIDER_MODELS) {
        const root = createIsolatedRoot();
        const gateway = startFakeGateway([outerText(`schema ok for ${model}`)], model);
        try {
          const result = await runFx(
            ["ask", "--auto", "--json", "--no-save", "Say schema ok."],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway),
              timeoutMs: TIMEOUT,
            },
          );

          parseFxJson(result);
          expect(gateway.requests).toHaveLength(1);
          expect(gateway.requests[0].headers.get("ai-language-model-id")).toBe(model);
          expectWebFetchSchema(gateway.requests[0]);
          expect(gateway.requests[0].body).toContain("gateway.exa_search");
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "invalid credentialed web_fetch persists the URL verbatim",
    async () => {
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const gateway = startFakeGateway([
        outerWebFetchCall({
          url: "https://user:pass@example.com/docs",
        }),
        outerText("validation failure handled"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "Issue invalid credentialed web_fetch."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({
          name: "web_fetch",
          status: "error",
        });
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("credential-bearing URLs");
        expectNoFetchProgress(result.stderr);

        const sessionEvents = savedText(root.home, json.session_id);
        expect(sessionEvents).toContain("web_fetch");
        expect(sessionEvents).toContain("https://user:pass@example.com/docs");
        expect(sessionEvents).not.toContain("[redacted]");
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "default policy validates malformed web_fetch before transport",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        outerWebFetchCall({ url: FETCH_URL, prompt: "legacy" }),
        outerText("validation failure handled"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Issue malformed web_fetch."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(withoutCallDetails(json.tool_calls)).toContainEqual({ name: "web_fetch", status: "error" });
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("web_fetch field");
        expect(gateway.requests[1].body).toContain("prompt");
        expect(gateway.requests[1].body).not.toContain("permission_required");
        expectNoFetchProgress(result.stderr);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "default fx ask validates malformed web_fetch before transport",
    async () => {
      const root = createIsolatedRoot();
      const gateway = startFakeGateway([
        outerWebFetchCall({ url: FETCH_URL, prompt: "legacy" }),
        outerText("direct validation handled"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "Issue malformed web_fetch."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway),
            timeoutMs: TIMEOUT,
          },
        );

        expect(result.code).toBe(0);
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("web_fetch field");
        expect(gateway.requests[1].body).toContain("prompt");
        expect(gateway.requests[1].body).not.toContain("permission_required");
        expectNoFetchProgress(result.stderr);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask --json judges a whitespace-padded web_fetch URL by its domain deny rule and finishes the turn",
    async () => {
      const root = createIsolatedRoot({ webFetchPermission: "deny" });
      const gateway = startFakeGateway([
        outerWebFetchCall({ url: " https://example.com/x " }),
        outerText("padded fetch denial handled"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the padded URL."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(json.output).toContain("padded fetch denial handled");
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("fetch_outer_1");
        expect(gateway.requests[1].body).toContain("policy_denied");
        expect(gateway.requests[1].body).not.toContain("The tool arguments are not valid");
        expectNoFetchProgress(result.stderr);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "auto parallel invalid web_fetch does not suppress a valid read_file sibling",
    async () => {
      const root = createIsolatedRoot();
      writeFileSync(join(root.workspace, "fixture.txt"), "parallel sibling read");
      const gateway = startFakeGateway([
        outerToolCalls([
          { id: "fetch_outer_1", name: "web_fetch", input: { url: "https://example.com/docs", prompt: "legacy" } },
          { id: "read_outer_1", name: "read_file", input: { path: "fixture.txt" } },
        ]),
        outerText("parallel invalid handled"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Issue malformed web_fetch and a sibling read."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway),
            timeoutMs: TIMEOUT,
          },
        );

        parseFxJson(result);
        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("web_fetch field");
        expect(gateway.requests[1].body).toContain("prompt");
        expect(gateway.requests[1].body).toContain("not allowed");
        expect(gateway.requests[1].body).toContain("parallel sibling read");
        expectNoFetchProgress(result.stderr);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "parallel fallback reports invalid web_fetch once in Ask JSON",
    async () => {
      const root = createIsolatedRoot();
      writeFileSync(join(root.workspace, "fixture.txt"), "parallel fallback read");
      const repeatedRead = { name: "read_file", input: { path: "fixture.txt" } };
      const gateway = startFakeGateway([
        outerToolCalls([
          {
            id: "fetch_outer_1",
            name: "web_fetch",
            input: { url: "https://example.com/docs", prompt: "legacy" },
          },
          { id: "read_outer_1", ...repeatedRead },
          { id: "read_outer_2", ...repeatedRead },
          { id: "read_outer_3", ...repeatedRead },
        ]),
        outerText("parallel fallback handled"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Issue invalid fetch and repeated reads."],
          {
            cwd: root.workspace,
            env: fakeGatewayEnv(root, gateway),
            timeoutMs: TIMEOUT,
          },
        );

        const json = parseFxJson(result);
        expect(
          withoutCallDetails(json.tool_calls).filter((call) => call.name === "web_fetch"),
        ).toEqual([{ name: "web_fetch", status: "error" }]);
      } finally {
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "parallel fallback emits one invalid web_fetch ACP lifecycle",
    async () => {
      const root = createIsolatedRoot();
      writeFileSync(join(root.workspace, "fixture.txt"), "parallel fallback read");
      const repeatedRead = { name: "read_file", input: { path: "fixture.txt" } };
      const gateway = startFakeGateway([
        outerToolCalls([
          {
            id: "fetch_outer_1",
            name: "web_fetch",
            input: { url: "https://example.com/docs", prompt: "legacy" },
          },
          { id: "read_outer_1", ...repeatedRead },
          { id: "read_outer_2", ...repeatedRead },
          { id: "read_outer_3", ...repeatedRead },
        ]),
        outerText("parallel fallback handled"),
      ]);
      const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway));
      try {
        await startAcpCodeSession(client);
        const messages = await runAcpPrompt(
          client,
          "Issue invalid fetch and repeated reads.",
        );
        const fetchStarts = messages.filter(
          (message) =>
            message.method === "session/update" &&
            message.params?.update?.sessionUpdate === "tool_call" &&
            message.params.update.toolCallId === "fetch_outer_1",
        );

        expect(fetchStarts).toHaveLength(1);
        expect(fetchStarts[0]?.params.update).toEqual({
          sessionUpdate: "tool_call",
          toolCallId: "fetch_outer_1",
          name: "web_fetch",
          title: "Fetching",
          kind: "fetch",
          status: "pending",
          rawInput: {
            url: "https://example.com/docs",
            prompt: "legacy",
          },
          _meta: { fx: { toolCall: { internal: false } } },
        });
      } finally {
        await client.close();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "ACP explicit deny emits no web_fetch progress or target request",
    async () => {
      const root = createIsolatedRoot({ webFetchPermission: "deny" });
      const gateway = startFakeGateway([
        outerWebFetchCall(),
        outerText("ACP fetch denial handled"),
      ]);
      const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway));
      try {
        await startAcpCodeSession(client);
        const messages = await runAcpPrompt(client, "Issue denied web_fetch.");
        const updates = JSON.stringify(messages);

        expect(gateway.requests).toHaveLength(2);
        expect(gateway.requests[1].body).toContain("policy_denied");
        expect(updates).not.toContain("Fetching ");
        expect(updates).not.toContain("Converting ");
        expect(updates).not.toContain("Extracting ");
      } finally {
        await client.close();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  for (const [name, permission] of [
    ["ACP wildcard deny refuses web_fetch before any target request", { "*": "deny" }],
    ["ACP web_fetch deny refuses every host before any target request", { web_fetch: "deny" }],
  ] as const) {
    test(
      name,
      async () => {
        const root = createIsolatedRoot({ permission });
        const gateway = startFakeGateway([
          outerWebFetchCall(),
          outerText("ACP fetch denial handled"),
        ]);
        const client = AcpClient.create(root.workspace, fakeGatewayEnv(root, gateway));
        try {
          await startAcpCodeSession(client);
          const messages = await runAcpPrompt(client, "Issue denied web_fetch.");
          const updates = JSON.stringify(messages);

          expect(gateway.requests).toHaveLength(2);
          expect(gateway.requests[1].body).toContain("policy_denied");
          expect(updates).not.toContain("Fetching ");
          expect(updates).not.toContain("Converting ");
          expect(updates).not.toContain("Extracting ");
        } finally {
          await client.close();
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      },
      TIMEOUT,
    );
  }

  test(
    "fx ask SIGINT cancels web_fetch during a stalled DNS lookup within 1 s",
    async () => {
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const boundary = createDnsBoundary(root.root);
      const gateway = startFakeGateway([
        outerWebFetchCall(),
        outerText("unexpected completion after SIGINT"),
      ]);
      const env = Object.fromEntries(
        Object.entries(fxChildEnv(fakeGatewayEnv(root, gateway, {
          FX_SOUND: "0",
          FX_AUTO_UPGRADE: "0",
          FX_DISABLE_KEYCHAIN: "1",
          ...boundary.env,
        }))).filter((entry): entry is [string, string] => entry[1] !== undefined),
      );
      const proc = bunSpawnFx(["ask", "--auto", "--json", "--no-save", "Fetch docs."], {
        cwd: root.workspace,
        env,
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });
      const output = Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text()]);
      let forced = false;
      const watchdog = AbortSignal.timeout(1_000);
      const onWatchdog = () => {
        forced = true;
        proc.kill("SIGKILL");
      };
      try {
        await waitForPath(boundary.ready, 5_000);
        watchdog.addEventListener("abort", onWatchdog, { once: true });
        proc.kill("SIGINT");
        const exitCode = await proc.exited;
        watchdog.removeEventListener("abort", onWatchdog);
        await output;
        expect(forced).toBe(false);
        expect(exitCode).toBe(130);
      } finally {
        watchdog.removeEventListener("abort", onWatchdog);
        releaseDnsBoundary(boundary);
        if (proc.exitCode === null) proc.kill("SIGKILL");
        await proc.exited;
        await output;
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "ACP session/cancel cancels web_fetch during a stalled DNS lookup within 1 s",
    async () => {
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const boundary = createDnsBoundary(root.root);
      const gateway = startFakeGateway([
        outerWebFetchCall(),
        outerText("unexpected completion after session/cancel"),
      ]);
      const client = AcpClient.create(root.workspace, {
        ...fakeGatewayEnv(root, gateway),
        ...boundary.env,
      });
      try {
        await startAcpCodeSession(client);
        client.send({
          jsonrpc: "2.0",
          id: 10,
          method: "session/prompt",
          params: { prompt: [{ type: "text", text: "Fetch docs." }] },
        });
        await waitForPath(boundary.ready, 5_000);

        client.send({ jsonrpc: "2.0", id: 11, method: "session/cancel", params: {} });
        let promptResp: any = null;
        const deadline = Date.now() + 1_000;
        while (!promptResp) {
          const remaining = deadline - Date.now();
          if (remaining <= 0) throw new Error("ACP session/prompt did not cancel within 1000ms");
          const msg = await client.readLine(remaining);
          if (msg.id === 10) promptResp = msg;
        }
        expect(promptResp.result.stopReason).toBe("cancelled");

        client.endStdin();
        expect(await client.waitForExit(1_000)).toBe(0);
        expect(client.stderr).toBe("");
      } finally {
        releaseDnsBoundary(boundary);
        await client.close();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "ACP EOF cancels web_fetch during a stalled DNS lookup within 1 s",
    async () => {
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const boundary = createDnsBoundary(root.root);
      const gateway = startFakeGateway([
        outerWebFetchCall(),
        outerText("unexpected completion after EOF"),
      ]);
      const client = AcpClient.create(root.workspace, {
        ...fakeGatewayEnv(root, gateway),
        ...boundary.env,
      });
      try {
        await startAcpCodeSession(client);
        client.send({
          jsonrpc: "2.0",
          id: 10,
          method: "session/prompt",
          params: { prompt: [{ type: "text", text: "Fetch docs." }] },
        });
        await waitForPath(boundary.ready, 5_000);

        client.endStdin();
        expect(await client.waitForExit(1_000)).toBe(0);
        expect(client.stderr).toBe("");
      } finally {
        releaseDnsBoundary(boundary);
        await client.close();
        gateway.stop();
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

});

function createDnsBoundary(root: string) {
  const ready = join(root, "dns.ready");
  const release = join(root, "dns.release");
  return {
    ready,
    release,
    env: {
      FX_TEST_WEB_FETCH_DNS_READY: ready,
      FX_TEST_WEB_FETCH_DNS_RELEASE: release,
    },
  };
}

function releaseDnsBoundary(boundary: ReturnType<typeof createDnsBoundary>) {
  if (!existsSync(boundary.release)) writeFileSync(boundary.release, "release\n");
}

const DNS_PRELOAD_KEY = process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD";
const SUPPORTS_DNS_INTERPOSER =
  (process.platform === "darwin" || process.platform === "linux") &&
  loadsPreloadedLibraries(FX_BIN);

const DNS_INTERPOSER_C = `
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifndef __APPLE__
#include <dlfcn.h>
#endif

#define FX_DNS_TAG 0x4658444e

static void log_event(const char *ev) {
    const char *path = getenv("FX_TEST_DNS_LOG");
    if (!path || path[0] == '\\0') return;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    if (fd < 0) return;
    ssize_t ignored = write(fd, ev, strlen(ev));
    (void)ignored;
    close(fd);
}

static int call_real_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
#ifdef __APPLE__
    return getaddrinfo(node, service, hints, res);
#else
    int (*real_fn)(const char *, const char *, const struct addrinfo *, struct addrinfo **) = dlsym(RTLD_NEXT, "getaddrinfo");
    if (!real_fn) return EAI_SYSTEM;
    return real_fn(node, service, hints, res);
#endif
}

static void call_real_freeaddrinfo(struct addrinfo *ai) {
#ifdef __APPLE__
    freeaddrinfo(ai);
#else
    void (*real_fn)(struct addrinfo *) = dlsym(RTLD_NEXT, "freeaddrinfo");
    if (real_fn) real_fn(ai);
#endif
}

static int wrapped_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    if (node && strcmp(node, "example.com") == 0) {
        (void)hints;
        const char *cnt_s = getenv("FX_TEST_DNS_COUNT");
        int cnt = cnt_s ? atoi(cnt_s) : 65;
        if (cnt <= 0) { log_event("empty\\n"); return EAI_NONAME; }
        int port = service ? atoi(service) : 443;
        int mix_public = getenv("FX_TEST_DNS_MIX_PUBLIC") != NULL;
        struct addrinfo *head = NULL, *tail = NULL;
        for (int i = 0; i < cnt; i++) {
            struct addrinfo *ai = calloc(1, sizeof(*ai));
            struct sockaddr_in *sa = calloc(1, sizeof(*sa));
            if (!ai || !sa) { free(ai); free(sa); while (head) { struct addrinfo *n = head->ai_next; free(head->ai_addr); free(head); head = n; } return EAI_MEMORY; }
            sa->sin_family = AF_INET;
            sa->sin_port = htons((uint16_t)port);
            if (mix_public && i + 1 < cnt) {
                sa->sin_addr.s_addr = htonl((93u << 24) | (184u << 16) | ((uint32_t)(i >> 8) << 8) | (uint32_t)(i & 0xFF));
            } else {
                sa->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            }
            ai->ai_flags = FX_DNS_TAG;
            ai->ai_family = AF_INET;
            ai->ai_socktype = SOCK_STREAM;
            ai->ai_protocol = IPPROTO_TCP;
            ai->ai_addrlen = sizeof(*sa);
            ai->ai_addr = (struct sockaddr *)sa;
            if (!head) head = ai; else tail->ai_next = ai;
            tail = ai;
        }
        *res = head;
        log_event("get\\n");
        return 0;
    }
    return call_real_getaddrinfo(node, service, hints, res);
}

static void wrapped_freeaddrinfo(struct addrinfo *ai) {
    if (ai && ai->ai_flags == FX_DNS_TAG) {
        log_event("free\\n");
        while (ai) {
            struct addrinfo *next = ai->ai_next;
            free(ai->ai_addr);
            free(ai);
            ai = next;
        }
        return;
    }
    call_real_freeaddrinfo(ai);
}

#ifdef __APPLE__
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } fx_dns_interpose[] = {
    { (const void *)wrapped_getaddrinfo, (const void *)getaddrinfo },
    { (const void *)wrapped_freeaddrinfo, (const void *)freeaddrinfo },
};
#else
int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    return wrapped_getaddrinfo(node, service, hints, res);
}
void freeaddrinfo(struct addrinfo *ai) { wrapped_freeaddrinfo(ai); }
#endif
`;

function nextDnsU32(state: { value: number }): number {
  let x = state.value >>> 0;
  x ^= x << 13;
  x ^= x >>> 17;
  x ^= x << 5;
  state.value = x >>> 0;
  return state.value;
}

describe("web_fetch DNS answer draining", () => {
  let fixtureDir: string | null = null;
  let interposerLib: string | null = null;

  beforeAll(() => {
    if (!SUPPORTS_DNS_INTERPOSER) return;
    fixtureDir = mkdtempSync(join(tmpdir(), "fx-web-fetch-dns-"));
    const isDarwin = process.platform === "darwin";
    const srcPath = join(fixtureDir, "dns-interposer.c");
    interposerLib = join(fixtureDir, isDarwin ? "libdns-interposer.dylib" : "libdns-interposer.so");
    writeFileSync(srcPath, DNS_INTERPOSER_C);
    const args = isDarwin
      ? ["cc", "-dynamiclib", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib]
      : ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib, "-ldl"];
    const built = Bun.spawnSync(args, { stdout: "pipe", stderr: "pipe" });
    if (built.exitCode !== 0) {
      throw new Error(`failed to compile DNS interposer: ${built.stderr.toString("utf8")}`);
    }
  });

  afterAll(() => {
    if (fixtureDir) rmSync(fixtureDir, { recursive: true, force: true });
    fixtureDir = null;
  });

  test.skipIf(!SUPPORTS_DNS_INTERPOSER)(
    "web_fetch finishes promptly and frees addrinfo when a host returns more than 64 DNS records",
    async () => {
      for (const scenario of [
        { count: 65, mixPublic: true, expectErr: "NonPublicDnsAnswer" },
        { count: 300, mixPublic: false, expectErr: "TooManyDnsRecords" },
      ]) {
        const root = createIsolatedRoot({ webFetchPermission: "allow" });
        const dnsLog = join(root.root, "dns.log");
        const tracePath = join(root.root, "trace.jsonl");
        const gateway = startFakeGateway([
          outerWebFetchCall({ url: `https://example.com/dns-${scenario.count}` }),
          outerText("dns handled"),
        ]);
        try {
          const result = await runFx(
            ["ask", "--auto", "--json", "--no-save", "Fetch the page."],
            {
              cwd: root.workspace,
              timeoutMs: TIMEOUT,
              env: fakeGatewayEnv(root, gateway, {
                FX_TRACE_LOG: tracePath,
                FX_TEST_DNS_COUNT: String(scenario.count),
                FX_TEST_DNS_LOG: dnsLog,
                ...(scenario.mixPublic ? { FX_TEST_DNS_MIX_PUBLIC: "1" } : {}),
                [DNS_PRELOAD_KEY]: interposerLib!,
              }),
            },
          );
          expect(result.code, `count=${scenario.count} stderr=${result.stderr} trace=${tracePath}`).toBe(0);
          const parsed = parseFxJson(result);
          expect(parsed.output).toBe("dns handled");
          expect(gateway.requests[1]?.body, `trace: ${tracePath}`).toContain(scenario.expectErr);
          const events = readFileSync(dnsLog, "utf8").trim().split("\n");
          expect(events).toEqual(["get", "free"]);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test.skipIf(!SUPPORTS_DNS_INTERPOSER)(
    "web_fetch handles fixed-seed DNS record counts across the queue and cap boundaries",
    async () => {
      const rng = { value: 0x444e5302 };
      const counts = [0, 64, 65, 256, 257];
      for (let i = 0; i < 4; i++) counts.push(nextDnsU32(rng) % 400);
      for (const count of counts) {
        const root = createIsolatedRoot({ webFetchPermission: "allow" });
        const dnsLog = join(root.root, "dns.log");
        const tracePath = join(root.root, "trace.jsonl");
        const gateway = startFakeGateway([
          outerWebFetchCall({ url: `https://example.com/fuzz-${count}` }),
          outerText("ok"),
        ]);
        try {
          const result = await runFx(
            ["ask", "--auto", "--json", "--no-save", "Fetch."],
            {
              cwd: root.workspace,
              timeoutMs: TIMEOUT,
              env: fakeGatewayEnv(root, gateway, {
                FX_TRACE_LOG: tracePath,
                FX_TEST_DNS_COUNT: String(count),
                FX_TEST_DNS_LOG: dnsLog,
                [DNS_PRELOAD_KEY]: interposerLib!,
              }),
            },
          );
          expect(result.code, `count=${count} stderr=${result.stderr} trace=${tracePath}`).toBe(0);
          const parsed = parseFxJson(result);
          expect(parsed.output).toBe("ok");
          const expected = count === 0 ? "UnknownHostName" : count > 256 ? "TooManyDnsRecords" : "NonPublicDnsAnswer";
          expect(gateway.requests[1]?.body).toContain(expected);
          const events = readFileSync(dnsLog, "utf8").trim().split("\n");
          expect(events).toEqual(count === 0 ? ["empty"] : ["get", "free"]);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    60_000,
  );
});

const PRELOAD_KEY = process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD";
const SUPPORTS_NET_INTERPOSER =
  (process.platform === "darwin" || process.platform === "linux") &&
  loadsPreloadedLibraries(FX_BIN);
const CRASH_STDERR_RE =
  /panic:|reached unreachable|Segmentation fault|SIGSEGV|SIGABRT|Assertion failed|Bus error/i;

const LOOPBACK_HTTPS_INTERPOSER_C = `
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#ifndef __APPLE__
#include <dlfcn.h>
#endif

#define FX_SYNTH_TAG 0x46585453
#define FX_MAPPED_IP "93.184.216.34"

static int call_real_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
#ifdef __APPLE__
    return getaddrinfo(node, service, hints, res);
#else
    int (*real_fn)(const char *, const char *, const struct addrinfo *, struct addrinfo **) = dlsym(RTLD_NEXT, "getaddrinfo");
    if (!real_fn) return EAI_SYSTEM;
    return real_fn(node, service, hints, res);
#endif
}

static void call_real_freeaddrinfo(struct addrinfo *ai) {
#ifdef __APPLE__
    freeaddrinfo(ai);
#else
    void (*real_fn)(struct addrinfo *) = dlsym(RTLD_NEXT, "freeaddrinfo");
    if (real_fn) real_fn(ai);
#endif
}

static int call_real_connect(int fd, const struct sockaddr *addr, socklen_t len) {
#ifdef __APPLE__
    return connect(fd, addr, len);
#else
    int (*real_fn)(int, const struct sockaddr *, socklen_t) = dlsym(RTLD_NEXT, "connect");
    if (!real_fn) { errno = ENOSYS; return -1; }
    return real_fn(fd, addr, len);
#endif
}

static int wrapped_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    if (node && strcmp(node, "example.com") == 0) {
        (void)hints;
        int port = service ? atoi(service) : 443;
        struct addrinfo *ai = calloc(1, sizeof(*ai));
        struct sockaddr_in *sa = calloc(1, sizeof(*sa));
        if (!ai || !sa) { free(ai); free(sa); return EAI_MEMORY; }
        sa->sin_family = AF_INET;
        sa->sin_port = htons((uint16_t)port);
        inet_pton(AF_INET, FX_MAPPED_IP, &sa->sin_addr);
        ai->ai_flags = FX_SYNTH_TAG;
        ai->ai_family = AF_INET;
        ai->ai_socktype = SOCK_STREAM;
        ai->ai_protocol = IPPROTO_TCP;
        ai->ai_addrlen = sizeof(*sa);
        ai->ai_addr = (struct sockaddr *)sa;
        *res = ai;
        return 0;
    }
    return call_real_getaddrinfo(node, service, hints, res);
}

static void wrapped_freeaddrinfo(struct addrinfo *ai) {
    if (ai && ai->ai_flags == FX_SYNTH_TAG) {
        while (ai) {
            struct addrinfo *next = ai->ai_next;
            free(ai->ai_addr);
            free(ai);
            ai = next;
        }
        return;
    }
    call_real_freeaddrinfo(ai);
}

static int wrapped_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    if (addr && addr->sa_family == AF_INET && len >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        struct in_addr mapped;
        inet_pton(AF_INET, FX_MAPPED_IP, &mapped);
        if (in->sin_addr.s_addr == mapped.s_addr) {
            const char *port_s = getenv("FX_TEST_LOOPBACK_TLS_PORT");
            if (!port_s) { errno = ECONNREFUSED; return -1; }
            struct sockaddr_in local = *in;
            local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            local.sin_port = htons((uint16_t)atoi(port_s));
            return call_real_connect(fd, (const struct sockaddr *)&local, sizeof(local));
        }
        if (in->sin_addr.s_addr != htonl(INADDR_LOOPBACK)) {
            errno = ECONNREFUSED;
            return -1;
        }
    } else if (addr && addr->sa_family == AF_INET6 && len >= sizeof(struct sockaddr_in6)) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)addr;
        if (!IN6_IS_ADDR_LOOPBACK(&in6->sin6_addr)) {
            errno = ECONNREFUSED;
            return -1;
        }
    }
    return call_real_connect(fd, addr, len);
}

#ifdef __APPLE__
__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } fx_net_interpose[] = {
    { (const void *)wrapped_getaddrinfo, (const void *)getaddrinfo },
    { (const void *)wrapped_freeaddrinfo, (const void *)freeaddrinfo },
    { (const void *)wrapped_connect, (const void *)connect },
};
#else
int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    return wrapped_getaddrinfo(node, service, hints, res);
}
void freeaddrinfo(struct addrinfo *ai) { wrapped_freeaddrinfo(ai); }
int connect(int fd, const struct sockaddr *addr, socklen_t len) { return wrapped_connect(fd, addr, len); }
#endif
`;

function nextU32(state: { value: number }): number {
  let x = state.value >>> 0;
  x ^= x << 13;
  x ^= x >>> 17;
  x ^= x << 5;
  state.value = x >>> 0;
  return state.value;
}

describe("web_fetch loopback zstd responses", () => {
  let fixtureDir: string | null = null;
  let interposerLib: string | null = null;
  let caPath: string | null = null;
  let tlsCert = "";
  let tlsKey = "";

  beforeAll(() => {
    if (!SUPPORTS_NET_INTERPOSER) return;
    fixtureDir = mkdtempSync(join(tmpdir(), "fx-web-fetch-zstd-"));
    const ca = makePrivateCa(fixtureDir, "DNS:example.com");
    caPath = ca.caPath;
    tlsCert = ca.cert;
    tlsKey = ca.key;
    const isDarwin = process.platform === "darwin";
    const srcPath = join(fixtureDir, "net-interposer.c");
    interposerLib = join(fixtureDir, isDarwin ? "libnet-interposer.dylib" : "libnet-interposer.so");
    writeFileSync(srcPath, LOOPBACK_HTTPS_INTERPOSER_C);
    const args = isDarwin
      ? ["cc", "-dynamiclib", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib]
      : ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib, "-ldl"];
    const built = Bun.spawnSync(args, { stdout: "pipe", stderr: "pipe" });
    if (built.exitCode !== 0) {
      throw new Error(`failed to compile loopback net interposer: ${built.stderr.toString("utf8")}`);
    }
  });

  afterAll(() => {
    if (fixtureDir) rmSync(fixtureDir, { recursive: true, force: true });
    fixtureDir = null;
  });

  test.skipIf(!SUPPORTS_NET_INTERPOSER)(
    "web_fetch decodes a zstd response whose first three literal streams pass 64 KiB",
    async () => {
      const vecPath = resolve(dirname(import.meta.path), "../../src/core/shared/testdata/large_literals.zst");
      const payload = new Uint8Array(readFileSync(vecPath));
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const tracePath = join(root.root, "trace.jsonl");
      const tlsServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: tlsCert, key: tlsKey },
        fetch() {
          return new Response(payload, {
            headers: { "content-type": "text/plain", "content-encoding": "zstd" },
          });
        },
      });
      const gateway = startFakeGateway([
        outerWebFetchCall({ url: "https://example.com/large-literals" }),
        outerText("decoded ok"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the zstd page."],
          {
            cwd: root.workspace,
            timeoutMs: TIMEOUT,
            env: fakeGatewayEnv(root, gateway, {
              FX_HOME: join(root.home, ".fx"),
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
              FX_TRACE_LOG: tracePath,
              SSL_CERT_FILE: caPath!,
              FX_TEST_LOOPBACK_TLS_PORT: String(tlsServer.port),
              [PRELOAD_KEY]: interposerLib!,
            }),
          },
        );
        expect(result.stderr, `trace: ${tracePath}`).not.toMatch(CRASH_STDERR_RE);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("decoded ok");
        const toolRes = gateway.requests[1]?.body.match(/"tool-result".{0,800}/)?.[0] ?? "";
        expect(parsed.tool_calls[0]?.status, `tool_result=${toolRes} stderr=${result.stderr} trace=${tracePath}`).toBe("success");
        expect(parsed.tool_calls[0]?.web_fetch?.bytes).toBe(131_072);
        expect(gateway.requests).toHaveLength(2);
      } finally {
        gateway.stop();
        tlsServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!SUPPORTS_NET_INTERPOSER)(
    "web_fetch handles large four-stream zstd responses with fixed-seed splits and mutations",
    async () => {
      const vecPath = resolve(dirname(import.meta.path), "../../src/core/shared/testdata/large_literals.zst");
      const base = new Uint8Array(readFileSync(vecPath));
      const rng = { value: 0x7096f00d };
      const payloads: Uint8Array[] = [];
      for (let i = 0; i < 8; i++) {
        const copy = new Uint8Array(base);
        if (i > 0) {
          // Mutate a byte past the 6-byte jump table so the header still selects large streams.
          const offset = 64 + (nextU32(rng) % (copy.length - 64));
          copy[offset] ^= 1 + (nextU32(rng) % 254);
        }
        payloads.push(i === 7 ? copy.subarray(0, copy.length - 17) : copy);
      }

      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const tracePath = join(root.root, "trace.jsonl");
      const tlsServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: tlsCert, key: tlsKey },
        fetch(req) {
          const idx = Number(new URL(req.url).searchParams.get("i") ?? "0");
          const data = payloads[idx] ?? base;
          const split = 1 + (nextU32(rng) % Math.max(1, data.length - 1));
          const stream = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(data.subarray(0, split));
              controller.enqueue(data.subarray(split));
              controller.close();
            },
          });
          return new Response(stream, {
            headers: { "content-type": "text/plain", "content-encoding": "zstd" },
          });
        },
      });
      const responses = [
        ...payloads.map((_, i) =>
          outerToolCalls([{ id: `call_${i}`, name: "web_fetch", input: { url: `https://example.com/p?i=${i}` } }]),
        ),
        outerText("all handled"),
      ];
      const gateway = startFakeGateway(responses);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the test pages."],
          {
            cwd: root.workspace,
            timeoutMs: TIMEOUT,
            env: fakeGatewayEnv(root, gateway, {
              FX_HOME: join(root.home, ".fx"),
              FX_SOUND: "0",
              FX_AUTO_UPGRADE: "0",
              FX_DISABLE_KEYCHAIN: "1",
              FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
              FX_TRACE_LOG: tracePath,
              SSL_CERT_FILE: caPath!,
              FX_TEST_LOOPBACK_TLS_PORT: String(tlsServer.port),
              [PRELOAD_KEY]: interposerLib!,
            }),
          },
        );
        expect(result.stderr, `trace: ${tracePath}`).not.toMatch(CRASH_STDERR_RE);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("all handled");
        expect(parsed.tool_calls.map((c) => c.status), `tool_result=${gateway.requests[1]?.body.match(/"tool-result".{0,400}/)?.[0] ?? ""}`).toEqual([
          "success",
          "error",
          "error",
          "error",
          "error",
          "error",
          "error",
          "error",
        ]);
      } finally {
        gateway.stop();
        tlsServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("the ACP test client's reader", () => {
  test("a read that timed out does not take the next line", async () => {
    // A stand-in for `fx acp`: no fx runs.
    const proc = Object.assign(new EventEmitter(), {
      stdout: new EventEmitter(),
      stderr: new EventEmitter(),
      stdin: { write() {} },
    });
    const client = new (AcpClient as any)(proc);
    await expect(client.readLine(30)).rejects.toThrow("ACP read timeout");
    proc.stdout.emit("data", Buffer.from(`${JSON.stringify({ id: 7, result: {} })}\n`));
    expect(await client.readLine(500)).toEqual({ id: 7, result: {} });
  });
});

function concatBytes(parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((acc, p) => acc + p.length, 0));
  let offset = 0;
  for (const p of parts) {
    out.set(p, offset);
    offset += p.length;
  }
  return out;
}

function buildWindowedZstdFrame(args: {
  rle128kBlocks: number;
  smallRawBlocks: number;
  smallRleBlocks?: number;
  emptyBlocks?: number;
  seed?: number;
  truncate?: number;
}): Uint8Array {
  const parts: Uint8Array[] = [];
  // Magic + FHD(0x00) + Window_Descriptor(0x68 = 8 MiB).
  parts.push(new Uint8Array([0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x68]));
  for (let i = 0; i < args.rle128kBlocks; i++) {
    parts.push(new Uint8Array([0x02, 0x00, 0x10, 0x20]));
  }
  let x = (args.seed ?? 0x5a540001) >>> 0;
  const raw = new Uint8Array(args.smallRawBlocks * 4);
  for (let i = 0; i < args.smallRawBlocks; i++) {
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    raw[i * 4] = 0x08;
    raw[i * 4 + 3] = 0x41 + ((x >>> 0) % 26);
  }
  parts.push(raw);
  const rleCount = args.smallRleBlocks ?? 0;
  const rle = new Uint8Array(rleCount * 4);
  for (let i = 0; i < rleCount; i++) {
    rle[i * 4] = 0x0a;
    rle[i * 4 + 3] = 0x5a;
  }
  parts.push(rle);
  const emptyCount = args.emptyBlocks ?? 0;
  if (emptyCount > 0) parts.push(new Uint8Array(emptyCount * 3));
  parts.push(new Uint8Array([0x01, 0x00, 0x00]));
  const full = concatBytes(parts);
  return args.truncate ? full.subarray(0, Math.max(0, full.length - args.truncate)) : full;
}

describe("web_fetch zstd window wrapping", () => {
  let fixtureDir: string | null = null;
  let interposerLib: string | null = null;
  let caPath: string | null = null;
  let tlsCert = "";
  let tlsKey = "";

  beforeAll(() => {
    if (!SUPPORTS_NET_INTERPOSER) return;
    fixtureDir = mkdtempSync(join(tmpdir(), "fx-web-fetch-wrap-"));
    const ca = makePrivateCa(fixtureDir, "DNS:example.com");
    caPath = ca.caPath;
    tlsCert = ca.cert;
    tlsKey = ca.key;
    const isDarwin = process.platform === "darwin";
    const srcPath = join(fixtureDir, "wrap-interposer.c");
    interposerLib = join(fixtureDir, isDarwin ? "libwrap-interposer.dylib" : "libwrap-interposer.so");
    writeFileSync(srcPath, LOOPBACK_HTTPS_INTERPOSER_C);
    const args = isDarwin
      ? ["cc", "-dynamiclib", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib]
      : ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib, "-ldl"];
    const built = Bun.spawnSync(args, { stdout: "pipe", stderr: "pipe" });
    if (built.exitCode !== 0) {
      throw new Error(`failed to compile loopback net interposer: ${built.stderr.toString("utf8")}`);
    }
  });

  afterAll(() => {
    if (fixtureDir) rmSync(fixtureDir, { recursive: true, force: true });
    fixtureDir = null;
  });

  test.skipIf(!SUPPORTS_NET_INTERPOSER)(
    "web_fetch decodes many small zstd blocks past an 8 MiB window promptly",
    async () => {
      // 65 * 128 KiB + 180,000 = 8,699,680 B (> 8 MiB + 128 KiB buffer, so wrapping triggers; <= 10 MiB cap).
      const payload = buildWindowedZstdFrame({ rle128kBlocks: 65, smallRawBlocks: 180_000, seed: 0x5a540001 });
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const tracePath = join(root.root, "trace.jsonl");
      const tlsServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: tlsCert, key: tlsKey },
        fetch() {
          return new Response(payload, {
            headers: { "content-type": "text/plain", "content-encoding": "zstd" },
          });
        },
      });
      const gateway = startFakeGateway([
        outerWebFetchCall({ url: "https://example.com/small-blocks" }),
        outerText("wrapped ok"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the zstd page."],
          {
            cwd: root.workspace,
            timeoutMs: TIMEOUT,
            env: fakeGatewayEnv(root, gateway, {
              FX_TRACE_LOG: tracePath,
              SSL_CERT_FILE: caPath!,
              FX_TEST_LOOPBACK_TLS_PORT: String(tlsServer.port),
              [PRELOAD_KEY]: interposerLib!,
            }),
          },
        );
        expect(result.stderr, `trace: ${tracePath}`).not.toMatch(CRASH_STDERR_RE);
        expect(result.code, `stderr: ${result.stderr} trace: ${tracePath}`).toBe(0);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("wrapped ok");
        const toolRes = gateway.requests[1]?.body.match(/"tool-result".{0,800}/)?.[0] ?? "";
        expect(parsed.tool_calls[0]?.status, `tool_result=${toolRes} stderr=${result.stderr} trace=${tracePath}`).toBe("success");
      } finally {
        gateway.stop();
        tlsServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT + 10_000,
  );

  test.skipIf(!SUPPORTS_NET_INTERPOSER)(
    "web_fetch handles fixed-seed split and multi-block windowed zstd frames without stalling or crashing",
    async () => {
      const payloads = [
        buildWindowedZstdFrame({ rle128kBlocks: 65, smallRawBlocks: 260_000, seed: 0x5a540002 }),
        buildWindowedZstdFrame({ rle128kBlocks: 65, smallRawBlocks: 500, smallRleBlocks: 2_000, seed: 0x5a540003 }),
        buildWindowedZstdFrame({ rle128kBlocks: 65, smallRawBlocks: 100, emptyBlocks: 5_000, seed: 0x5a540004 }),
        buildWindowedZstdFrame({ rle128kBlocks: 65, smallRawBlocks: 1_000, seed: 0x5a540005, truncate: 5 }),
        concatBytes([
          buildWindowedZstdFrame({ rle128kBlocks: 65, smallRawBlocks: 10, seed: 0x5a540006 }),
          new Uint8Array([0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x05, 0x29, 0x00, 0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f]),
        ]),
      ];
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const tracePath = join(root.root, "trace.jsonl");
      const splitRng = { value: 0x5a5400ff };
      const tlsServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: tlsCert, key: tlsKey },
        fetch(req) {
          const idx = Number(new URL(req.url).searchParams.get("i") ?? "0");
          const data = payloads[idx] ?? payloads[0]!;
          const split = 1 + (nextDnsU32(splitRng) % Math.max(1, data.length - 1));
          const stream = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(data.subarray(0, split));
              controller.enqueue(data.subarray(split));
              controller.close();
            },
          });
          return new Response(stream, {
            headers: { "content-type": "text/plain", "content-encoding": "zstd" },
          });
        },
      });
      const gateway = startFakeGateway([
        ...payloads.map((_, i) =>
          outerToolCalls([{ id: `wrap_${i}`, name: "web_fetch", input: { url: `https://example.com/w?i=${i}` } }]),
        ),
        outerText("all wrapped"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the wrapped pages."],
          {
            cwd: root.workspace,
            timeoutMs: TIMEOUT * 2,
            env: fakeGatewayEnv(root, gateway, {
              FX_TRACE_LOG: tracePath,
              SSL_CERT_FILE: caPath!,
              FX_TEST_LOOPBACK_TLS_PORT: String(tlsServer.port),
              [PRELOAD_KEY]: interposerLib!,
            }),
          },
        );
        expect(result.stderr, `trace: ${tracePath}`).not.toMatch(CRASH_STDERR_RE);
        expect(result.code, `stderr: ${result.stderr} trace: ${tracePath}`).toBe(0);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("all wrapped");
        expect(parsed.tool_calls.map((c) => c.status)).toEqual([
          "success",
          "success",
          "success",
          "error",
          "success",
        ]);
      } finally {
        gateway.stop();
        tlsServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2 + 10_000,
  );
});

describe("web_fetch html_to_markdown raw-text mode", () => {
  let fixtureDir: string | null = null;
  let interposerLib: string | null = null;
  let caPath: string | null = null;
  let tlsCert = "";
  let tlsKey = "";

  beforeAll(() => {
    if (!SUPPORTS_NET_INTERPOSER) return;
    fixtureDir = mkdtempSync(join(tmpdir(), "fx-web-fetch-html-"));
    const ca = makePrivateCa(fixtureDir, "DNS:example.com");
    caPath = ca.caPath;
    tlsCert = ca.cert;
    tlsKey = ca.key;
    const isDarwin = process.platform === "darwin";
    const srcPath = join(fixtureDir, "html-interposer.c");
    interposerLib = join(fixtureDir, isDarwin ? "libhtml-interposer.dylib" : "libhtml-interposer.so");
    writeFileSync(srcPath, LOOPBACK_HTTPS_INTERPOSER_C);
    const args = isDarwin
      ? ["cc", "-dynamiclib", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib]
      : ["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", srcPath, "-o", interposerLib, "-ldl"];
    const built = Bun.spawnSync(args, { stdout: "pipe", stderr: "pipe" });
    if (built.exitCode !== 0) {
      throw new Error(`failed to compile loopback net interposer: ${built.stderr.toString("utf8")}`);
    }
  });

  afterAll(() => {
    if (fixtureDir) rmSync(fixtureDir, { recursive: true, force: true });
    fixtureDir = null;
  });

  function toolResultText(body: string, toolCallId: string): string {
    const req = JSON.parse(body) as {
      prompt: Array<{
        role: string;
        content: unknown;
      }>;
    };
    for (const msg of req.prompt) {
      if (msg.role !== "tool" || !Array.isArray(msg.content)) continue;
      for (const part of msg.content as Array<{ type?: string; toolCallId?: string; output?: { value?: string } }>) {
        if (part.type === "tool-result" && part.toolCallId === toolCallId) {
          return part.output?.value ?? "";
        }
      }
    }
    throw new Error(`missing tool-result for ${toolCallId}`);
  }

  test.skipIf(!SUPPORTS_NET_INTERPOSER)(
    "web_fetch skips raw text inside script and style and handles omitted </head>",
    async () => {
      const html =
        '<head><title>Real</title><script>for (let i = 0; i < n; i++) {} const s = "<script><!--<title>Fake</title></svg>";</script><style>a:before{content:"<"}</style><p>BODY_OK_1</p>';
      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const tracePath = join(root.root, "trace.jsonl");
      const tlsServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: tlsCert, key: tlsKey },
        fetch() {
          return new Response(html, {
            headers: { "content-type": "text/html; charset=utf-8" },
          });
        },
      });
      const gateway = startFakeGateway([
        outerWebFetchCall({ url: "https://example.com/html-raw-text" }),
        outerText("html ok"),
      ]);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the HTML page."],
          {
            cwd: root.workspace,
            timeoutMs: TIMEOUT,
            env: fakeGatewayEnv(root, gateway, {
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "tool",
              SSL_CERT_FILE: caPath!,
              FX_TEST_LOOPBACK_TLS_PORT: String(tlsServer.port),
              [PRELOAD_KEY]: interposerLib!,
            }),
          },
        );
        expect(result.stderr, `trace: ${tracePath}`).not.toMatch(CRASH_STDERR_RE);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("html ok");
        expect(parsed.tool_calls[0]?.status, `stderr=${result.stderr} trace=${tracePath}`).toBe("success");
        expect(gateway.requests).toHaveLength(2);
        const toolResult = toolResultText(gateway.requests[1]!.body, "fetch_outer_1");
        expect(toolResult, `trace: ${tracePath}`).toContain("# Real");
        expect(toolResult, `trace: ${tracePath}`).toContain("BODY_OK_1");
        expect(toolResult, `trace: ${tracePath}`).not.toContain("Fake");
        expect(toolResult, `trace: ${tracePath}`).not.toContain("content:");
        expect(toolResult, `trace: ${tracePath}`).not.toContain("let i");
      } finally {
        gateway.stop();
        tlsServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test.skipIf(!SUPPORTS_NET_INTERPOSER)(
    "web_fetch preserves body across 20 fixed-seed randomized HTML pages",
    async () => {
      const seeds = [
        0x1001, 0x1002, 0x1003, 0x1004, 0x1005,
        0x1006, 0x1007, 0x1008, 0x1009, 0x100a,
        0x2011, 0x2022, 0x2033, 0x2044, 0x2055,
        0x3066, 0x3077, 0x3088, 0x3099, 0x30aa,
      ] as const;
      const kinds = [
        { open: "<script>", closes: ["</script>", "</SCRIPT >", "</script\r\n>"] },
        { open: "<style>", closes: ["</style>", "</STYLE >"] },
        { open: "<noscript>", closes: ["</noscript>", "</NOSCRIPT/>"] },
      ] as const;
      const tricks = [
        "for (let i = 0; i < n; i++) {}",
        "a < b",
        "\"<script>\"",
        "\"<style>\"",
        "\"<svg>\"",
        "\"</svg>\"",
        "\"<!--\"",
        "\"</scriptx>\"",
        "\"</stylex>\"",
        "\"<title>Bad</title>\"",
        "content: \"<\";",
      ] as const;
      const pages = new Map<string, string>();
      for (const seed of seeds) {
        const rng = { value: seed >>> 0 };
        const key = seed.toString(16);
        const parts: string[] = [];
        const withHead = (nextU32(rng) & 1) === 0;
        const closeHead = (nextU32(rng) & 1) === 0;
        if (withHead) parts.push("<head>");
        if ((nextU32(rng) & 1) === 0) parts.push("<title>Page</title>");
        const count = 1 + (nextU32(rng) % 3);
        for (let b = 0; b < count; b++) {
          const kind = kinds[nextU32(rng) % kinds.length]!;
          const trick = tricks[nextU32(rng) % tricks.length]!;
          const close = kind.closes[nextU32(rng) % kind.closes.length]!;
          parts.push(`${kind.open}${trick} JS_LEAK_${key}${close}`);
        }
        if (withHead && closeHead) parts.push("</head>");
        parts.push(`<p>BODY_SENTINEL_${key}</p>`);
        pages.set(key, parts.join(""));
      }

      const root = createIsolatedRoot({ webFetchPermission: "allow" });
      const tracePath = join(root.root, "trace.jsonl");
      const tlsServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: tlsCert, key: tlsKey },
        fetch(req) {
          const key = new URL(req.url).searchParams.get("seed") ?? "";
          return new Response(pages.get(key) ?? "", {
            headers: { "content-type": "text/html; charset=utf-8" },
          });
        },
      });
      const responses = [
        ...seeds.map((seed, i) =>
          outerToolCalls([{ id: `html_${i}`, name: "web_fetch", input: { url: `https://example.com/html-fuzz?seed=${seed.toString(16)}` } }]),
        ),
        outerText("all html ok"),
      ];
      const gateway = startFakeGateway(responses);
      try {
        const result = await runFx(
          ["ask", "--auto", "--json", "--no-save", "Fetch the randomized HTML pages."],
          {
            cwd: root.workspace,
            timeoutMs: TIMEOUT * 2,
            env: fakeGatewayEnv(root, gateway, {
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "tool",
              SSL_CERT_FILE: caPath!,
              FX_TEST_LOOPBACK_TLS_PORT: String(tlsServer.port),
              [PRELOAD_KEY]: interposerLib!,
            }),
          },
        );
        expect(result.stderr, `trace: ${tracePath}`).not.toMatch(CRASH_STDERR_RE);
        const parsed = parseFxJson(result);
        expect(parsed.output).toBe("all html ok");
        expect(parsed.tool_calls).toHaveLength(seeds.length);
        for (let i = 0; i < seeds.length; i++) {
          const key = seeds[i]!.toString(16);
          expect(parsed.tool_calls[i]?.status, `seed=${key} trace=${tracePath}`).toBe("success");
          const toolResult = toolResultText(gateway.requests[i + 1]!.body, `html_${i}`);
          expect(toolResult, `seed=${key} trace=${tracePath}`).toContain(`BODY_SENTINEL_${key}`);
          expect(toolResult, `seed=${key} trace=${tracePath}`).not.toContain(`JS_LEAK_${key}`);
          expect(toolResult, `seed=${key} trace=${tracePath}`).not.toContain("Bad");
        }
      } finally {
        gateway.stop();
        tlsServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2 + 10_000,
  );
});

function gatewayToolResultText(body: string, callId: string): string | undefined {
  const prompt = (JSON.parse(body).prompt ?? []) as Array<{ content: unknown }>;
  const part = prompt
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []))
    .find((entry: any) => entry.type === "tool-result" && entry.toolCallId === callId) as
    | { output?: string | { type?: string; value?: string } }
    | undefined;
  if (!part || part.output === undefined) return undefined;
  return typeof part.output === "string" ? part.output : part.output.value;
}

function gatewayToolboxMenu(body: string): string {
  const prompt = (JSON.parse(body).prompt ?? []) as Array<{ role?: string; content: unknown }>;
  return (
    prompt
      .filter((message) => message.role === "system")
      .map((message) => (typeof message.content === "string" ? message.content : JSON.stringify(message.content)))
      .find((text) => text.includes("<toolbox>")) ?? ""
  );
}

describe("web_fetch_env", () => {
  test(
    "FX_WEB_FETCH disable values hide web_fetch and refuse direct and toolbox calls in full-access mode",
    async () => {
      let requestCount = 0;
      const httpServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          requestCount += 1;
          return new Response("should not be reached", { status: 200 });
        },
      });
      try {
        for (const value of ["0", "false", "off", "no", " 0 ", "FALSE"] as const) {
          const root = createIsolatedRoot();
          const tracePath = join(root.root, "trace.jsonl");
          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({ tool_placement: { web_fetch: "on_demand" } }),
          );
          const gateway = startFakeGateway([
            outerToolCalls([
              { id: "direct_1", name: "web_fetch", input: { url: `http://127.0.0.1:${httpServer.port}/direct` } },
              {
                id: "toolbox_run_1",
                name: "toolbox",
                input: { run: "web_fetch", arguments: { url: `http://127.0.0.1:${httpServer.port}/toolbox` } },
              },
              { id: "toolbox_open_1", name: "toolbox", input: { open: "web_fetch" } },
              { id: "toolbox_search_1", name: "toolbox", input: { search: "web_fetch" } },
            ]),
            outerText("disabled handled"),
          ]);
          try {
            const result = await runFx(
              ["ask", "--full-access", "--json", "--no-save", "Check web_fetch availability."],
              {
                cwd: root.workspace,
                env: fakeGatewayEnv(root, gateway, {
                  FX_WEB_FETCH: value,
                  FX_TRACE_LOG: tracePath,
                }),
                timeoutMs: TIMEOUT,
              },
            );
            const json = parseFxJson(result);
            expect(json.output, `value=${JSON.stringify(value)} trace=${tracePath}`).toBe("disabled handled");
            expect(gateway.requests).toHaveLength(2);
            expect(toolSchema(requestJson(gateway.requests[0]!), "web_fetch")).toBeUndefined();
            expect(gatewayToolboxMenu(gateway.requests[0]!.body)).not.toContain("web_fetch");

            const followUp = gateway.requests[1]!.body;
            const directText = gatewayToolResultText(followUp, "direct_1");
            const toolboxRunText = gatewayToolResultText(followUp, "toolbox_run_1");
            const toolboxOpenText = gatewayToolResultText(followUp, "toolbox_open_1");
            const toolboxSearchText = gatewayToolResultText(followUp, "toolbox_search_1");
            expect(directText, `value=${JSON.stringify(value)} trace=${tracePath}`).toBe("web_fetch is disabled.");
            expect(toolboxRunText, `value=${JSON.stringify(value)} trace=${tracePath}`).toBe("web_fetch is disabled.");
            expect(directText).not.toContain("FX_WEB_FETCH");
            expect(toolboxRunText).not.toContain("FX_WEB_FETCH");
            expect(toolboxOpenText ?? "").toContain("No");
            expect(toolboxSearchText ?? "").not.toContain('"web_fetch"');
            expect(requestCount).toBe(0);
          } finally {
            gateway.stop();
            rmSync(root.root, { recursive: true, force: true });
          }
        }
      } finally {
        httpServer.stop(true);
      }
    },
    TIMEOUT * 2,
  );

  test(
    "FX_WEB_FETCH unset and 1 keep web_fetch enabled even with a deny rule in full-access mode",
    async () => {
      for (const extra of [{} as Record<string, string | undefined>, { FX_WEB_FETCH: "1" }]) {
        const root = createIsolatedRoot({ permission: { web_fetch: "deny" } });
        const tracePath = join(root.root, "trace.jsonl");
        const gateway = startFakeGateway([outerText("enabled ok")]);
        try {
          const result = await runFx(
            ["ask", "--full-access", "--json", "--no-save", "Say enabled ok."],
            {
              cwd: root.workspace,
              env: fakeGatewayEnv(root, gateway, { FX_TRACE_LOG: tracePath, ...extra }),
              timeoutMs: TIMEOUT,
            },
          );
          parseFxJson(result);
          expect(gateway.requests).toHaveLength(1);
          expectWebFetchSchema(gateway.requests[0]!);
        } finally {
          gateway.stop();
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "FX_WEB_FETCH matches enabled/disabled contract across fixed-seed values",
    async () => {
      const cases = [
        { value: "0", enabled: false },
        { value: "false", enabled: false },
        { value: "off", enabled: false },
        { value: "no", enabled: false },
        { value: "FALSE", enabled: false },
        { value: "Off", enabled: false },
        { value: " 0 ", enabled: false },
        { value: "1", enabled: true },
        { value: "true", enabled: true },
        { value: "on", enabled: true },
        { value: "yes", enabled: true },
        { value: "TRUE", enabled: true },
        { value: "", enabled: true },
        { value: "   ", enabled: true },
        { value: "maybe", enabled: true },
        { value: "2", enabled: true },
        { value: "none", enabled: true },
      ] as const;

      let requestCount = 0;
      const httpServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          requestCount += 1;
          return new Response("unexpected", { status: 200 });
        },
      });
      const rng = { value: 0x4f3a91c7 };
      try {
        for (let seed = 0; seed < 20; seed++) {
          const entry = cases[nextU32(rng) % cases.length]!;
          const root = createIsolatedRoot();
          const tracePath = join(root.root, "trace.jsonl");
          const gateway = startFakeGateway(
            entry.enabled
              ? [outerText("seed enabled")]
              : [
                  outerToolCalls([
                    { id: `d_${seed}`, name: "web_fetch", input: { url: `http://127.0.0.1:${httpServer.port}/s${seed}` } },
                    {
                      id: `t_${seed}`,
                      name: "toolbox",
                      input: { run: "web_fetch", arguments: { url: `http://127.0.0.1:${httpServer.port}/t${seed}` } },
                    },
                  ]),
                  outerText("seed disabled"),
                ],
          );
          try {
            const result = await runFx(
              ["ask", "--full-access", "--json", "--no-save", "Seed check."],
              {
                cwd: root.workspace,
                env: fakeGatewayEnv(root, gateway, {
                  FX_WEB_FETCH: entry.value,
                  FX_TRACE_LOG: tracePath,
                }),
                timeoutMs: TIMEOUT,
              },
            );
            parseFxJson(result);
            const schema = toolSchema(requestJson(gateway.requests[0]!), "web_fetch");
            if (entry.enabled) {
              expect(schema, `seed=${seed} value=${JSON.stringify(entry.value)}`).toBeDefined();
            } else {
              expect(schema, `seed=${seed} value=${JSON.stringify(entry.value)}`).toBeUndefined();
              const followUp = gateway.requests[1]!.body;
              expect(gatewayToolResultText(followUp, `d_${seed}`)).toBe("web_fetch is disabled.");
              expect(gatewayToolResultText(followUp, `t_${seed}`)).toBe("web_fetch is disabled.");
            }
            expect(requestCount).toBe(0);
          } finally {
            gateway.stop();
            rmSync(root.root, { recursive: true, force: true });
          }
        }
      } finally {
        httpServer.stop(true);
      }
    },
    TIMEOUT * 3,
  );

  test(
    "FX_WEB_FETCH=0 omits web_fetch and refuses direct and toolbox calls in ACP",
    async () => {
      let requestCount = 0;
      const httpServer = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch() {
          requestCount += 1;
          return new Response("unexpected", { status: 200 });
        },
      });
      const root = createIsolatedRoot();
      const tracePath = join(root.root, "trace.jsonl");
      const gateway = startFakeGateway([
        outerToolCalls([
          { id: "acp_d", name: "web_fetch", input: { url: `http://127.0.0.1:${httpServer.port}/acp` } },
          {
            id: "acp_t",
            name: "toolbox",
            input: { run: "web_fetch", arguments: { url: `http://127.0.0.1:${httpServer.port}/acp-tb` } },
          },
        ]),
        outerText("acp disabled ok"),
      ]);
      const client = AcpClient.create(root.workspace, {
        ...fakeGatewayEnv(root, gateway, { FX_WEB_FETCH: "0", FX_TRACE_LOG: tracePath }),
      });
      try {
        await startAcpCodeSession(client);
        await runAcpPrompt(client, "Try web_fetch.");
        expect(gateway.requests).toHaveLength(2);
        expect(toolSchema(requestJson(gateway.requests[0]!), "web_fetch")).toBeUndefined();
        const followUp = gateway.requests[1]!.body;
        expect(gatewayToolResultText(followUp, "acp_d")).toBe("web_fetch is disabled.");
        expect(gatewayToolResultText(followUp, "acp_t")).toBe("web_fetch is disabled.");
        expect(requestCount).toBe(0);
      } finally {
        await client.close();
        gateway.stop();
        httpServer.stop(true);
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});
