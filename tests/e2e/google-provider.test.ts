import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer, connect as netConnect, type AddressInfo, type Socket } from "node:net";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx } from "../evals/eval-helpers";
import {
  functionCallReply,
  isPermissionReviewRequest,
  pendingCallSteps,
  unsignedFunctionCallError,
  unsignedFunctionCallResponse,
} from "./gemini-review-fake";
import { TmuxSession, tmuxAvailable, shellQuote } from "./tmux-helpers";
import { paddedPng, solidPng } from "./fixtures/image-encoding";
import { makePrivateCa } from "./fixtures/private-ca";
import { waitForNewTraceReport } from "./trace-report";

const TIMEOUT = 30_000;
const MODEL = "gemini-4-hydrogen";
/** The model fx picks on the Google route when none is saved or named. */
const DEFAULT_MODEL = "gemini-helium";
const HELIUM_LIST = {
  models: ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-helium", "gemini-4-carbon", "gemini-4-neon"].map((id) => ({
    name: `models/${id}`, supportedGenerationMethods: ["generateContent"], thinking: true,
  })),
};
/** Google's answer for a model an account cannot use. */
const MODEL_NOT_FOUND = { error: { code: "model_not_found", message: "The specified model was not found." } };
const TITLE_MODEL = "gemini-3.5-flash-lite";
const TEST_API_KEY = "AIza-fake-gemini-key-for-e2e-tests";

type SseEvent = readonly [name: string, data: string | Record<string, unknown>];

type RecordedRequest = {
  method: string;
  path: string;
  query: string;
  headers: Headers;
  rawBody: string;
  body: any;
};

type FakeGeminiHandler = (
  request: RecordedRequest,
  conversationIndex: number,
) => Response | Promise<Response>;

function formatSse(events: readonly SseEvent[]): string {
  return events
    .map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`)
    .join("");
}

function sseResponse(events: readonly SseEvent[]): Response {
  return new Response(formatSse(events), {
    status: 200,
    headers: { "content-type": "text/event-stream" },
  });
}

function textTurnResponse(
  text: string,
  options: {
    interactionId?: string;
    thought?: { signature: string; summary: string };
  } = {},
): Response {
  const id = options.interactionId ?? "int_text_1";
  const events: SseEvent[] = [
    ["interaction.created", {
      event_type: "interaction.created",
      interaction: { id, status: "in_progress", object: "interaction", model: MODEL },
    }],
  ];
  let index = 0;
  if (options.thought) {
    events.push(
      ["step.start", { event_type: "step.start", index, step: { type: "thought" } }],
      ["step.delta", {
        event_type: "step.delta",
        index,
        delta: { type: "thought_summary", content: { type: "text", text: options.thought.summary } },
      }],
      ["step.delta", {
        event_type: "step.delta",
        index,
        delta: { type: "thought_signature", signature: options.thought.signature },
      }],
      ["step.stop", { event_type: "step.stop", index }],
    );
    index += 1;
  }
  events.push(
    ["step.start", { event_type: "step.start", index, step: { type: "model_output" } }],
    ["step.delta", { event_type: "step.delta", index, delta: { type: "text", text } }],
    ["step.stop", { event_type: "step.stop", index }],
    ["interaction.completed", {
      event_type: "interaction.completed",
      interaction: { id, status: "completed", usage: { total_input_tokens: 12, total_output_tokens: 6 } },
    }],
    ["done", "[DONE]"],
  );
  return sseResponse(events);
}

function thoughtAndToolCallResponse(params: {
  interactionId?: string;
  thoughtSignature: string;
  thoughtSummary: string;
  callId: string;
  toolName: string;
  args: Record<string, unknown>;
}): Response {
  const id = params.interactionId ?? "int_tool_1";
  return sseResponse([
    ["interaction.created", {
      event_type: "interaction.created",
      interaction: { id, status: "in_progress", object: "interaction", model: MODEL },
    }],
    ["step.start", { event_type: "step.start", index: 0, step: { type: "thought" } }],
    ["step.delta", {
      event_type: "step.delta",
      index: 0,
      delta: { type: "thought_summary", content: { type: "text", text: params.thoughtSummary } },
    }],
    ["step.delta", {
      event_type: "step.delta",
      index: 0,
      delta: { type: "thought_signature", signature: params.thoughtSignature },
    }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ["step.start", {
      event_type: "step.start",
      index: 1,
      step: { type: "function_call", id: params.callId, name: params.toolName, arguments: params.args },
    }],
    ["step.stop", { event_type: "step.stop", index: 1 }],
    ["interaction.completed", {
      event_type: "interaction.completed",
      interaction: { id, status: "requires_action", usage: { total_input_tokens: 18, total_output_tokens: 11 } },
    }],
    ["done", "[DONE]"],
  ]);
}

/** The first 4-byte piece of `key` that `text` holds, or null when it holds none. */
function pieceOfKey(text: string, key: string): string | null {
  for (let at = 0; at + 4 <= key.length; at++) {
    const piece = key.slice(at, at + 4);
    if (text.includes(piece)) return piece;
  }
  return null;
}

function isTitleGenerationRequest(body: any): boolean {
  return (
    body?.model === TITLE_MODEL &&
    typeof body?.system_instruction === "string" &&
    body.system_instruction.includes("Generate a short title")
  );
}

const roots: string[] = [];
const servers: Array<{ stop(closeActiveConnections?: boolean): void }> = [];

afterEach(() => {
  for (const server of servers.splice(0)) server.stop(true);
  for (const root of roots.splice(0)) cleanupIsolatedTestHome(root);
});

function createGeminiFixture(handler: FakeGeminiHandler, options: { modelList?: object; holdModelList?: Promise<void>; modelListStatus?: number } = {}) {
  const root = realpathSync(createIsolatedTestHome());
  roots.push(root);
  const home = join(root, "home");
  const fxHome = join(root, "fx-home");
  const workspace = join(root, "workspace");
  mkdirSync(home, { recursive: true });
  mkdirSync(fxHome, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(fxHome, "settings.json"), "{}\n");

  const requests: RecordedRequest[] = [];
  const titleRequests: RecordedRequest[] = [];
  const allRequests: RecordedRequest[] = [];
  const modelListRequests: RecordedRequest[] = [];

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const rawBody = await request.text();
      let body: any = null;
      if (rawBody.length > 0) {
        try {
          body = JSON.parse(rawBody);
        } catch {
          body = rawBody;
        }
      }
      const recorded: RecordedRequest = {
        method: request.method,
        path: url.pathname,
        query: url.search,
        headers: new Headers(request.headers),
        rawBody,
        body,
      };
      allRequests.push(recorded);
      if (request.method === "GET" && url.pathname === "/v1beta/models") {
        modelListRequests.push(recorded);
        if (options.holdModelList) await options.holdModelList;
        if (options.modelListStatus) return Response.json({ error: { code: options.modelListStatus, message: "list down" } }, { status: options.modelListStatus });
        return Response.json(options.modelList ?? FAKE_MODEL_LIST);
      }
      if (isTitleGenerationRequest(body)) {
        titleRequests.push(recorded);
        return textTurnResponse("Saved Gemini Session", { interactionId: `int_title_${titleRequests.length}` });
      }
      const index = requests.length;
      requests.push(recorded);
      return handler(recorded, index);
    },
  });
  servers.push(server);

  const baseUrl = `http://127.0.0.1:${server.port}`;
  const env: Record<string, string | undefined> = {
    HOME: home,
    FX_HOME: fxHome,
    GEMINI_API_KEY: TEST_API_KEY,
    FX_TEST_GEMINI_BASE_URL: baseUrl,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_MODEL: undefined,
    FX_PROVIDER: undefined,
    FX_GATEWAY_BASE_URL: undefined,
    FX_GATEWAY_CHAT_URL: undefined,
  };

  return { root, home, fxHome, workspace, baseUrl, env, requests, titleRequests, allRequests, modelListRequests };
}

/** The live model list fx reads before it chats; kept out of `requests`. */
const FAKE_MODEL_LIST = {
  models: [
    { name: "models/gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", supportedGenerationMethods: ["generateContent"], thinking: true },
    { name: "models/gemini-3.8-flash", displayName: "Gemini 3.8 Flash", supportedGenerationMethods: ["generateContent"], thinking: true },
    { name: "models/gemini-4-carbon", displayName: "Gemini 4 Carbon", supportedGenerationMethods: ["generateContent"], thinking: true },
    { name: "models/gemini-4-neon", displayName: "Gemini 4 Neon", supportedGenerationMethods: ["generateContent"], thinking: true },
  ],
};

function collectFilesRecursively(dir: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      out.push(...collectFilesRecursively(full));
    } else if (entry.isFile()) {
      out.push(full);
    }
  }
  return out;
}

/** A CONNECT proxy in front of a local TLS server, which can refuse the next
 * tunnel with 407: the proxy a company network answers with when its
 * credentials are wrong. */
async function startRefusingConnectProxy(targetPort: number) {
  const seen = { targets: [] as string[], refusals: 0 };
  let refuseNext = false;
  const sockets = new Set<Socket>();
  const server = createServer((sock) => {
    sockets.add(sock);
    sock.on("close", () => sockets.delete(sock));
    sock.on("error", () => {});
    let buf = Buffer.alloc(0);
    const onHead = (chunk: Buffer) => {
      buf = Buffer.concat([buf, chunk]);
      const end = buf.indexOf("\r\n\r\n");
      if (end < 0) return;
      sock.off("data", onHead);
      const head = buf.subarray(0, end + 4).toString("latin1");
      const rest = buf.subarray(end + 4);
      seen.targets.push(head.split("\r\n")[0] ?? "");
      if (refuseNext) {
        refuseNext = false;
        seen.refusals += 1;
        sock.end('HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="fx"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');
        return;
      }
      const up = netConnect(targetPort, "127.0.0.1", () => {
        sock.write("HTTP/1.1 200 Connection established\r\n\r\n");
        if (rest.length > 0) up.write(rest);
        sock.pipe(up);
        up.pipe(sock);
      });
      up.on("error", () => sock.destroy());
      sock.on("close", () => up.destroy());
    };
    sock.on("data", onHead);
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const port = (server.address() as AddressInfo).port;
  return {
    port,
    url: `http://127.0.0.1:${port}`,
    seen,
    refuseNextTunnel() { refuseNext = true; },
    close: () => { for (const sock of sockets) sock.destroy(); server.close(); },
  };
}

describe("Google provider (Gemini API key)", () => {
  for (const status of [401, 403, 500]) {
    test(`Google diagnostics do not verify a key from the fallback list after HTTP ${status}`, async () => {
      const f = createGeminiFixture(() => textTurnResponse("unexpected"), { modelListStatus: status });
      const opts = { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "google" }, timeoutMs: TIMEOUT };
      const result = await runFx(["doctor", "auth", "--json"], opts);
      expect(f.modelListRequests).toHaveLength(1);
      expect(result.code).toBe(1);
      expect(JSON.parse(result.stdout).checks).toContainEqual(expect.objectContaining({
        name: status === 500 ? "provider" : "auth", status: "fail",
      }));
      expect(result.stdout).not.toContain("accepted the credential");
      expect(result.stdout).not.toContain("is available");
      const models = await runFx(["models", "ls", "--json"], opts);
      expect(JSON.parse(models.stdout).ids).toContain(DEFAULT_MODEL);
      expect(f.requests).toHaveLength(0);
    });
  }

  test("direct Google rejects a Gateway model ID without sending a prompt", async () => {
    const f = createGeminiFixture(() => textTurnResponse("unexpected"));
    const result = await runFx(["ask", "--provider", "google", "--model", "google/gemini-4-neon", "--no-save", "hello"], {
      cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT,
    });
    expect(f.requests).toHaveLength(0);
    expect(result.code).toBe(1);
    expect(result.stderr).toContain("without the google/ prefix");
  });

  test("Google diagnostics confirm a key with a live list", async () => {
    const f = createGeminiFixture(() => textTurnResponse("unexpected"), { modelList: HELIUM_LIST });
    const result = await runFx(["doctor", "auth"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "google" }, timeoutMs: TIMEOUT });
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("Google accepted the credential");
    expect(f.modelListRequests).toHaveLength(1);
    expect(f.requests).toHaveLength(0);
  });

  test("Google diagnostics and ask offer plan sign-in and both key options on first use", async () => {
    const f = createGeminiFixture(() => textTurnResponse("unexpected"));
    const opts = { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "google", GEMINI_API_KEY: undefined }, timeoutMs: TIMEOUT };
    const ask = await runFx(["ask", "--no-save", "hello"], opts);
    const doctor = await runFx(["doctor", "auth", "--json"], opts);
    expect(ask.code).toBe(1);
    expect(doctor.code).toBe(1);
    const check = JSON.parse(doctor.stdout).checks[0];
    for (const text of [ask.stderr, check.detail, check.fix]) {
      expect(text).toMatch(/fx login google(?! --api-key)/);
      expect(text).toContain("fx login google --api-key");
      expect(text).toContain("GEMINI_API_KEY");
    }
    expect(f.allRequests).toHaveLength(0);
  });

  test("Google saved alias survives provider selection and retains its reasoning levels", async () => {
    const f = createGeminiFixture(() => textTurnResponse("ALIAS_OK"), { modelListStatus: 500 });
    const alias = "gemini-flash-lite-latest";
    writeFileSync(join(f.fxHome, "settings.json"), JSON.stringify({ models: { google: alias } }));
    const opts = { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT };
    const selected = await runFx(["provider", "google"], opts);
    expect(selected.code).toBe(0);
    const status = await runFx(["status", "--json"], opts);
    expect(JSON.parse(status.stdout).model).toBe(alias);
    const reply = await runFx(["ask", "--effort", "minimal", "--no-save", "hello"], opts);
    expect(reply.code).toBe(0);
    expect(f.requests[0].body.model).toBe(alias);
    expect(f.requests[0].body.generation_config.thinking_level).toBe("minimal");
  });

  test("lists the live-only gemini-3.8-flash and asks it with no thinking level", async () => {
    const f = createGeminiFixture(() => textTurnResponse("Hello from 3.8 Flash!"));

    const models = await runFx(
      ["models", "--json"],
      { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "google" }, timeoutMs: TIMEOUT },
    );
    expect(models.code).toBe(0);
    // Google lists Hydrogen first; fx shows Neon, Carbon, Hydrogen, then the rest in Google's order.
    expect(JSON.parse(models.stdout).ids).toEqual(["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "gemini-3.8-flash"]);

    const ask = await runFx(
      ["ask", "--provider", "google", "--model", "gemini-3.8-flash", "--no-save", "Say hello"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );
    expect(ask.code).toBe(0);
    expect(ask.stdout).toContain("Hello from 3.8 Flash!");
    expect(f.requests).toHaveLength(1);
    expect(f.requests[0]!.body.model).toBe("gemini-3.8-flash");
    expect(f.requests[0]!.body.generation_config?.thinking_level).toBeUndefined();
  }, TIMEOUT);

  test("lists a 300-byte Gemini model ID from the live model list", async () => {
    const id = `gemini-${"a".repeat(293)}`;
    expect(Buffer.byteLength(id)).toBe(300);
    const f = createGeminiFixture(() => textTurnResponse("unused"), {
      modelList: {
        models: [{ name: `models/${id}`, displayName: "Long Id", supportedGenerationMethods: ["generateContent"], thinking: true }],
      },
    });

    const models = await runFx(
      ["models", "--json"],
      { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "google" }, timeoutMs: TIMEOUT },
    );
    expect(models.code).toBe(0);
    expect(f.modelListRequests.length).toBeGreaterThan(0);
    expect(JSON.parse(models.stdout).ids).toContain(id);
  }, TIMEOUT);

  test("streams text to stdout with required /v1beta/interactions headers and body shape", async () => {
    const f = createGeminiFixture(() => textTurnResponse("Hello from fake Gemini!"));

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Say hello"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    expect(result.stderr).toBe("");
    expect(result.stdout).toContain("Hello from fake Gemini!");
    expect(f.requests).toHaveLength(1);

    const req = f.requests[0]!;
    expect(req.method).toBe("POST");
    expect(req.path).toBe("/v1beta/interactions");
    expect(req.query).toBe("");
    expect(req.headers.get("x-goog-api-key")).toBe(TEST_API_KEY);
    expect(req.headers.get("authorization")).toBeNull();
    expect(req.headers.get("dpop")).toBeNull();
    expect(req.headers.get("x-goog-user-project")).toBeNull();
    expect(req.headers.get("user-agent")?.startsWith("fx/")).toBe(true);

    expect(f.modelListRequests.length).toBeGreaterThan(0);
    for (const list of f.modelListRequests) {
      expect(list.query).toBe("?pageSize=1000");
      expect(list.headers.get("x-goog-api-key")).toBe(TEST_API_KEY);
      expect(list.headers.get("authorization")).toBeNull();
    }

    expect(req.body.model).toBe(DEFAULT_MODEL);
    expect(req.body.store).toBe(false);
    expect(req.body.stream).toBe(true);
    expect(req.body.max_output_tokens).toBeUndefined();
    expect(req.body.generation_config?.max_output_tokens).toBeUndefined();
  }, TIMEOUT);

  test("sends an attached image as a Gemini image part and finishes the turn", async () => {
    const f = createGeminiFixture(() => textTurnResponse("A small logo."));
    const image = join(f.workspace, "logo.png");
    const png = readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png"));
    writeFileSync(image, png);

    const result = await runFx(
      ["ask", "--provider", "google", "--model", "gemini-4-neon", "--no-save", "--image", image, "whats this ?"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    if (result.code !== 0) throw new Error(result.stdout + result.stderr);
    expect(result.stderr).not.toContain("invalid request measurement");
    expect(result.stdout).toContain("A small logo.");
    expect(f.requests).toHaveLength(1);
    const user = f.requests[0]!.body.input.at(-1);
    expect(user.type).toBe("user_input");
    expect(user.content[0].type).toBe("text");
    expect(user.content[0].text.endsWith("whats this ?")).toBe(true);
    expect(user.content).toContainEqual({ type: "image", mime_type: "image/png", data: png.toString("base64") });
  }, TIMEOUT);

  describe("images from a tool", () => {
    const LOGO = readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png"));
    const GIF = Buffer.from("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7", "base64");
    const imagePart = (bytes: Buffer) => ({ type: "image", mime_type: "image/png", data: bytes.toString("base64") });
    const reads = (...paths: string[]) => sseResponse([
      ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_reads", status: "in_progress", object: "interaction", model: MODEL } }],
      ["step.start", { event_type: "step.start", index: 0, step: { type: "thought", signature: "sig-reads" } }],
      ["step.stop", { event_type: "step.stop", index: 0 }],
      ...paths.flatMap((path, at): SseEvent[] => [
        ["step.start", { event_type: "step.start", index: at + 1, step: { type: "function_call", id: `read_${at}`, name: "read_file", arguments: { path } } }],
        ["step.stop", { event_type: "step.stop", index: at + 1 }],
      ]),
      ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_reads", status: "requires_action", usage: { total_input_tokens: 20, total_output_tokens: 5 } } }],
      ["done", "[DONE]"],
    ]);
    const pick = <T,>(values: readonly T[], random: (below: number) => number): T => values[random(values.length)]!;
    const results = (request: RecordedRequest | undefined) => request!.body.input.filter((step: any) => step.type === "function_result");
    const ask = (f: ReturnType<typeof createGeminiFixture>, args: string[]) =>
      runFx(["ask", "--provider", "google", "--model", MODEL, "--permission-mode", "full-access", ...args], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });

    test("reach the model in the next step, and again after a resume", async () => {
      const f = createGeminiFixture((_request, index) => index === 0 ? reads("one.png", "two.png") : textTurnResponse(`SEEN_${index}`));
      const other = Buffer.concat([LOGO, Buffer.from([0])]);
      writeFileSync(join(f.workspace, "one.png"), LOGO);
      writeFileSync(join(f.workspace, "two.png"), other);
      const first = await ask(f, ["--json", "What is in the images?"]);
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const live = results(f.requests[1]);
      expect(live.map((step: any) => step.call_id)).toEqual(["read_0", "read_1"]);
      expect(live.map((step: any) => step.result.slice(1))).toEqual([[imagePart(LOGO)], [imagePart(other)]]);
      for (const step of live) expect(step.result[0]).toEqual({ type: "text", text: expect.stringContaining("image attached (image/png") });

      const resumed = await ask(f, ["--json", "--resume", JSON.parse(first.stdout).session_id, "And the colors?"]);
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      const again = results(f.requests[2]);
      expect(again.map((step: any) => step.result.slice(1))).toEqual(live.map((step: any) => step.result.slice(1)));
      for (const step of again) expect(step.result[0].text).toContain("image attached (image/png");
    }, TIMEOUT);

    test("of a type Google does not take in a tool result stay out, and the note says so", async () => {
      const f = createGeminiFixture((_request, index) => index === 0 ? reads("anim.gif") : textTurnResponse("GIF_NOTED"));
      writeFileSync(join(f.workspace, "anim.gif"), GIF);
      const result = await ask(f, ["--no-save", "What is in the GIF?"]);
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1]!.rawBody).not.toContain('"type":"image"');
      expect(results(f.requests[1])[0].result.content).toStartWith(
        "[Image not sent: this provider takes no image/gif from a tool.",
      );
    }, TIMEOUT);

    test("get the limits of attached images: 21 wide and 101 small ones all reach the model", async () => {
      for (const { count, base } of [{ count: 21, base: solidPng(3420, 2224) }, { count: 101, base: solidPng(64, 64) }]) {
        const names = Array.from({ length: count }, (_, index) => `image-${index}.png`);
        const f = createGeminiFixture((_request, index) => index === 0 ? reads(...names) : textTurnResponse("ALL_SEEN"));
        names.forEach((name, index) => writeFileSync(join(f.workspace, name), paddedPng(base, index + 1)));
        const result = await ask(f, ["--no-save", "Count the images."]);
        if (result.code !== 0) throw new Error(result.stdout + result.stderr);
        const sent = results(f.requests.at(-1)).map((step: any) => step.result.slice?.(1) ?? []);
        expect(sent).toEqual(names.map((name) => [imagePart(readFileSync(join(f.workspace, name)))]));
        expect(f.requests.at(-1)!.rawBody).not.toContain("not sent");
      }
    }, TIMEOUT * 2);

    test("that Google refuses leave the next try, and the turn goes on", async () => {
      const f = createGeminiFixture((request, index) => {
        if (index === 0) return reads("one.png");
        if (request.rawBody.includes('"type":"image"')) {
          return Response.json({ error: { code: "invalid_request", message: "Unable to process input image." } }, { status: 400 });
        }
        return textTurnResponse("WENT_ON");
      });
      writeFileSync(join(f.workspace, "one.png"), LOGO);
      const result = await ask(f, ["--no-save", "What is in the image?"]);
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("WENT_ON");
      expect(f.requests.map((request) => request.rawBody.includes('"type":"image"'))).toEqual([false, true, false]);
      expect(results(f.requests[2])[0].result.content).toContain("[1 image from this result not sent: the provider refused a request that carried it.]");
    }, TIMEOUT);

    test("keep a request under Google's 20 MB, oldest images first", async () => {
      const f = createGeminiFixture((_request, index) => index === 0 ? reads("0.png", "1.png", "2.png", "3.png", "4.png", "5.png") : textTurnResponse("FITS"));
      // A PNG may carry any ancillary chunk, so 3.6 MB of one makes a valid small picture large.
      const big = (fill: number) => {
        const body = Buffer.concat([Buffer.from("teSt"), Buffer.alloc(3_600_000, fill)]);
        const length = Buffer.alloc(4);
        length.writeUInt32BE(body.length - 4);
        const crc = Buffer.alloc(4);
        crc.writeUInt32BE(Bun.hash.crc32(body));
        return Buffer.concat([LOGO.subarray(0, 33), length, body, crc, LOGO.subarray(33)]);
      };
      for (let at = 0; at < 6; at += 1) writeFileSync(join(f.workspace, `${at}.png`), big(65 + at));
      const result = await ask(f, ["--no-save", "Compare the images."]);
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(2);
      expect(Buffer.byteLength(f.requests[1]!.rawBody)).toBeLessThan(20_000_000);
      const sent = results(f.requests[1]).map((step: any) => Array.isArray(step.result));
      expect(sent.at(-1)).toBe(true);
      expect(sent[0]).toBe(false);
      expect(sent).toEqual([...sent].sort());
      expect(results(f.requests[1])[0].result.content).toContain("size limit");
    }, TIMEOUT);

    test("of random files never crash fx, and only whole images of a type Google takes are sent", async () => {
      const seed = 7501;
      const one = async (run: number) => {
        // mulberry32, so a failing run repeats from its number.
        let state = seed + run * 7919;
        const random = (below: number) => {
          state = (state + 0x6d2b79f5) | 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) % below;
        };
        const files = Array.from({ length: 1 + random(4) }, (_, at) => {
          const kind = random(4);
          const base = kind === 1 ? GIF : LOGO;
          // Bytes after the image's end make each file its own.
          const whole = Buffer.concat([base, Buffer.from([run, at, random(256)])]);
          if (kind === 2) return { name: `cut-${at}.png`, bytes: whole.subarray(0, random(base.length)), whole: false };
          if (kind === 3) return { name: `noise-${at}.png`, bytes: Buffer.from(Array.from({ length: random(4000) }, () => random(256))), whole: false };
          return { name: `image-${at}.${pick(["png", "gif", "jpg", "txt"], random)}`, bytes: whole, whole: kind === 0 };
        });
        const refuse = random(4) === 0;
        const f = createGeminiFixture((request, index) => {
          if (index === 0) return reads(...files.map((file) => file.name));
          if (refuse && request.rawBody.includes('"type":"image"')) return Response.json({ error: { code: "invalid_request", message: "Unable to process input image." } }, { status: 400 });
          return textTurnResponse("LOOKED");
        });
        for (const file of files) writeFileSync(join(f.workspace, file.name), file.bytes);
        const result = await ask(f, ["What is in the files?"]);
        const steps = results(f.requests[1]);
        const parts = steps.map((step: any) => Array.isArray(step.result) ? step.result.filter((part: any) => part.type === "image") : []);
        return {
          number: run,
          code: result.code,
          answered: result.stdout.includes("LOOKED"),
          crashed: /panic|Segmentation/.test(result.stdout + result.stderr),
          leaked: (result.stdout + result.stderr).includes(TEST_API_KEY),
          order: steps.map((step: any) => step.call_id),
          types: parts.flat().every((part: any) => ["image/png", "image/jpeg", "image/webp"].includes(part.mime_type)),
          // A whole PNG arrives byte for byte, whatever its name says.
          sent: files.map((file, at) => !file.whole || parts[at]?.length === 1 && parts[at][0].data === file.bytes.toString("base64")),
          // After a refusal that names an image, no later request has one.
          last: !refuse || !f.requests.at(-1)!.rawBody.includes('"type":"image"'),
          expected: files.map((_, at) => `read_${at}`),
        };
      };
      for (let run = 0; run < 60; run += 3) {
        for (const { expected, ...outcome } of await Promise.all([one(run), one(run + 1), one(run + 2)])) {
          expect(outcome).toEqual({
            number: outcome.number, code: 0, answered: true, crashed: false, leaked: false, order: expected, types: true, sent: expected.map(() => true), last: true,
          });
        }
      }
    }, TIMEOUT * 2);

    test.skipIf(!tmuxAvailable())("reach a subagent's model too", async () => {
      const child: RecordedRequest[] = [];
      let main = 0;
      const f = createGeminiFixture((request) => {
        if (request.rawBody.includes("You are the subagent") && request.rawBody.includes("viewer")) {
          child.push(request);
          return child.length === 1 ? reads("one.png") : textTurnResponse("CHILD_SAW_IT");
        }
        main += 1;
        if (main > 1) return textTurnResponse(`MAIN_${main}`);
        return functionCallReply({
          model: MODEL, id: "int_spawn", callId: "call_viewer", name: "subagent", signature: "sig-spawn",
          args: { request: { action: "message", agent: "viewer", message: "Look at one.png" } },
        });
      });
      writeFileSync(join(f.workspace, "one.png"), LOGO);
      const session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN), cwd: f.workspace, width: 120, height: 40,
        env: { ...f.env, FX_PROVIDER: "google", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access" },
      });
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Ask a subagent about one.png.");
        await session.waitForText("MAIN_3", TIMEOUT);
        expect(results(child[1])[0].result.at(-1)).toEqual(imagePart(LOGO));
      } finally {
        await session.kill();
      }
    }, TIMEOUT);
  });

  describe("a model that is not made for chat", () => {
    const IMAGE_MODEL = "gemini-3.1-flash-image";
    const onlyImage = (bytes: number, text?: string) => sseResponse([
      ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_image", status: "in_progress", object: "interaction", model: IMAGE_MODEL } }],
      ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
      ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "image", mime_type: "image/png", data: Buffer.alloc(bytes, 7).toString("base64") } }],
      ...(text ? [["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }] as SseEvent] : []),
      ["step.stop", { event_type: "step.stop", index: 0 }],
      ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_image", status: "completed", usage: { total_input_tokens: 12, total_output_tokens: 1290 } } }],
      ["done", "[DONE]"],
    ]);
    const ask = (f: ReturnType<typeof createGeminiFixture>) =>
      runFx(["ask", "--json", "--provider", "google", "--model", IMAGE_MODEL, "--no-save", "Draw a cat"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });

    test("and answers with only an image ends the turn on a clear error after one request", async () => {
      // A real image is larger than any text event; 3 MB is a common size.
      for (const bytes of [64, 3_000_000]) {
        const f = createGeminiFixture(() => onlyImage(bytes));
        const result = await ask(f);
        expect(f.requests).toHaveLength(1);
        expect(result.code).toBe(1);
        const shown = result.stdout + result.stderr;
        expect(shown).toContain(`${IMAGE_MODEL} answered with only an image or other media, which fx cannot show. Choose a chat model.`);
        expect(shown).not.toContain("Done.");
        expect(JSON.parse(result.stdout).usage).toMatchObject({ input_tokens: 12, output_tokens: 1290 });
      }
    }, TIMEOUT);

    test("and answers with only an image leaves no part of the image in the saved chat or the next request", async () => {
      const f = createGeminiFixture((_request, index) => index === 0 ? onlyImage(3_000_000) : textTurnResponse("NEXT_OK"));
      const opts = { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT };
      const drawn = await runFx(["ask", "--json", "--provider", "google", "--model", IMAGE_MODEL, "Draw a cat"], opts);
      const session = JSON.parse(drawn.stdout).session_id;
      const next = await runFx(["ask", "--provider", "google", "--model", MODEL, "--resume", session, "And now?"], opts);
      expect(next.stdout).toContain("NEXT_OK");
      // The image is one repeated byte, so any piece of it holds this text.
      const piece = Buffer.alloc(24, 7).toString("base64");
      expect(f.requests[1]!.rawBody).not.toContain(piece);
      const saved = collectFilesRecursively(f.fxHome);
      expect(saved.length).toBeGreaterThan(1);
      for (const path of saved) expect(readFileSync(path, "latin1")).not.toContain(piece);
    }, TIMEOUT);

    test("in a random, cut, or split answer never crashes fx, never passes for a good answer, and leaves no part of an image", async () => {
      const seed = 7504;
      const one = async (run: number) => {
        // mulberry32, so a failing run repeats from its number.
        let state = seed + run * 7919;
        const random = (below: number) => {
          state = (state + 0x6d2b79f5) | 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) % below;
        };
        const data = Buffer.alloc(24 + random(60_000), 7).toString("base64");
        const parts = Array.from({ length: 1 + random(4) }, () => (["image", "audio", "video", "text", "something_new"] as const)[random(5)]!);
        const inStart = random(3) === 0;
        const part = (type: string) => type === "text" ? { type, text: "SOME_TEXT" } : { type, mime_type: `${type}/x`, data };
        const whole = Buffer.from(formatSse([
          ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_random", status: "in_progress", object: "interaction", model: IMAGE_MODEL } }],
          ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output", ...(inStart ? { content: parts.map(part) } : {}) } }],
          ...(inStart ? [] : parts.map((type): SseEvent => ["step.delta", { event_type: "step.delta", index: 0, delta: part(type) }])),
          ["step.stop", { event_type: "step.stop", index: 0 }],
          ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_random", status: "completed", usage: { total_input_tokens: 12, total_output_tokens: 90 } } }],
          ["done", "[DONE]"],
        ]));
        const cut = random(4) === 0;
        const media = parts.some((type) => ["image", "audio", "video"].includes(type));
        const text = parts.includes("text");
        const f = createGeminiFixture((_request, index) => {
          if (index > 0) return textTurnResponse("NEXT_OK");
          const bytes = cut ? whole.subarray(0, random(whole.length)) : whole;
          return new Response(new ReadableStream({
            start(controller) {
              for (let at = 0; at < bytes.length;) {
                const size = [1, 7, 64, 5000][random(4)]!;
                controller.enqueue(bytes.subarray(at, at + size));
                at += size;
              }
              controller.close();
            },
          }), { headers: { "content-type": "text/event-stream" } });
        });
        const result = await runFx(["ask", "--provider", "google", "--model", IMAGE_MODEL, "Draw a cat"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
        const shown = result.stdout + result.stderr;
        const piece = Buffer.alloc(24, 7).toString("base64");
        const saved = collectFilesRecursively(f.fxHome).map((path) => readFileSync(path, "latin1")).join("");
        return {
          run,
          ended: result.code === 0 || result.code === 1,
          crashed: /panic|Segmentation/.test(shown),
          leaked: (shown + saved).includes(TEST_API_KEY),
          image: (shown + saved + f.requests.slice(1).map((request) => request.rawBody).join("")).includes(piece),
          // An answer cut by the network is sent again, so only a whole one is judged.
          right: cut || (text ? result.code === 0 && shown.includes("SOME_TEXT")
            : !media || result.code === 1 && f.requests.length === 1 && shown.includes("answered with only an image or other media")),
        };
      };
      for (let run = 0; run < 90; run += 3) {
        for (const { run: number, ...outcome } of await Promise.all([one(run), one(run + 1), one(run + 2)])) {
          expect({ number, ...outcome }).toEqual({ number, ended: true, crashed: false, leaked: false, image: false, right: true });
        }
      }
    }, TIMEOUT * 2);

    test("keeps the text of an answer that also has an image", async () => {
      const f = createGeminiFixture(() => onlyImage(64, "Here is a cat."));
      const result = await ask(f);
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).final_output).toBe("Here is a cat.");
    }, TIMEOUT);

    test("and is refused by Google gives a clear error after one request", async () => {
      for (const message of ["Function calling is not enabled for this model.", "Request contains an invalid argument."]) {
        const f = createGeminiFixture(() => Response.json({ error: { code: "invalid_request", message } }, { status: 400 }));
        const result = await ask(f);
        expect(f.requests).toHaveLength(1);
        expect(result.code).toBe(1);
        expect(JSON.parse(result.stdout).output).toBe(`HTTP 400: ${IMAGE_MODEL} is not made for chat. Choose a chat model.\n`);
      }
    }, TIMEOUT);
  });

  test("a chat model's refusal shows Google's own sentence, without the key", async () => {
    for (const message of ["Invalid value for thinking_level: high", "Request blocked due to safety violations (harmful content)."]) {
      const f = createGeminiFixture(() => Response.json({ error: { code: "invalid_request", message: `${message} key=${TEST_API_KEY}` } }, { status: 400 }));
      const result = await runFx(["ask", "--provider", "google", "--model", MODEL, "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
      expect(result.code).toBe(1);
      expect(f.requests).toHaveLength(1);
      expect(result.stderr).toContain(`HTTP 400: Google says: ${message}`);
      expect(result.stderr).not.toContain("Gemini request failed");
      expect(result.stderr).not.toContain(TEST_API_KEY);
    }
  }, TIMEOUT);

  test("a chat model's refusal without a reason shows no raw answer", async () => {
    for (const body of ["", "<html>Bad Request</html>", '{"error":{"code":"invalid_request"}}']) {
      const f = createGeminiFixture(() => new Response(body, { status: 400 }));
      const result = await runFx(["ask", "--provider", "google", "--model", MODEL, "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
      expect(result.code).toBe(1);
      expect(result.stderr.trim()).toBe("fx ask: HTTP 400: Gemini request failed (HTTP 400).");
    }
  }, TIMEOUT);

  test("sends 21 oversized and 101 small attached images directly to Gemini without the 20-image cliff or 100-image cap", async () => {
    const f = createGeminiFixture(() => textTurnResponse("ALL_SEEN"));
    const wideBase = solidPng(3420, 2224);
    const widePaths = Array.from({ length: 21 }, (_, index) => {
      const path = join(f.workspace, `wide-${index + 1}.png`);
      writeFileSync(path, paddedPng(wideBase, index + 1));
      return path;
    });
    const tinyBase = solidPng(64, 64);
    const tinyPaths = Array.from({ length: 101 }, (_, index) => {
      const path = join(f.workspace, `tiny-${index + 1}.png`);
      writeFileSync(path, paddedPng(tinyBase, index + 1));
      return path;
    });

    const imageCount = (body: { input: Array<{ content?: unknown }> }) =>
      body.input
        .flatMap((entry) => (Array.isArray(entry.content) ? entry.content : []) as Array<{ type?: string }>)
        .filter((part) => part.type === "image").length;

    const wide = await runFx(
      ["ask", "--provider", "google", "--model", "gemini-4-neon", "--no-save", ...widePaths.flatMap((p) => ["--image", p]), "Count these wide images."],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );
    expect(wide.code, wide.stdout + wide.stderr).toBe(0);
    const tiny = await runFx(
      ["ask", "--provider", "google", "--model", "gemini-4-neon", "--no-save", ...tinyPaths.flatMap((p) => ["--image", p]), "Count these small images."],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );
    expect(tiny.code, tiny.stdout + tiny.stderr).toBe(0);
    expect(f.requests).toHaveLength(2);
    expect({
      wide: imageCount(f.requests[0]!.body),
      wideCliffNotice: /(?:2000|3000) per side/.test(f.requests[0]!.rawBody),
      tiny: imageCount(f.requests[1]!.body),
      tinyNotSent: f.requests[1]!.rawBody.includes("not sent"),
    }).toEqual({
      wide: 21,
      wideCliffNotice: false,
      tiny: 101,
      tinyNotSent: false,
    });
  }, TIMEOUT * 2);

  test("with no model named, asks gemini-helium at the named effort with the attached image", async () => {
    const f = createGeminiFixture(() => textTurnResponse("A small logo."), { modelList: HELIUM_LIST });
    const image = join(f.workspace, "logo.png");
    const png = readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png"));
    writeFileSync(image, png);

    const result = await runFx(
      ["ask", "--provider", "google", "--effort", "minimal", "--no-save", "--image", image, "whats this ?"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    if (result.code !== 0) throw new Error(result.stdout + result.stderr);
    expect(result.stdout).toContain("A small logo.");
    expect(result.stderr).toBe("");
    expect(f.requests).toHaveLength(1);
    const body = f.requests[0]!.body;
    expect(body.model).toBe("gemini-helium");
    expect(body.generation_config.thinking_level).toBe("minimal");
    expect(body.input.at(-1).content).toContainEqual({ type: "image", mime_type: "image/png", data: png.toString("base64") });
  }, TIMEOUT);

  test("gemini-helium takes each of its five thinking levels, and none on auto", async () => {
    const f = createGeminiFixture(() => textTurnResponse("LEVEL_OK"), { modelList: HELIUM_LIST });
    const levels = ["minimal", "low", "medium", "high", "xhigh"];
    for (const level of [...levels, "auto"]) {
      const result = await runFx(
        ["ask", "--provider", "google", "--model", "gemini-helium", "--effort", level, "--no-save", "hello"],
        { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
      );
      if (result.code !== 0) throw new Error(`${level}: ${result.stdout}${result.stderr}`);
    }
    expect(f.requests.map((request) => request.body.model)).toEqual(Array(6).fill("gemini-helium"));
    expect(f.requests.map((request) => request.body.generation_config?.thinking_level)).toEqual([...levels, undefined]);
  }, TIMEOUT * 2);

  test("lists Helium first on the Google route, then Neon, Carbon, Hydrogen, with or without a live list", async () => {
    const env = { FX_PROVIDER: "google" };
    const live = createGeminiFixture(() => textTurnResponse("unused"), { modelList: HELIUM_LIST });
    const listed = await runFx(["models", "--json"], { cwd: live.workspace, env: { ...live.env, ...env }, timeoutMs: TIMEOUT });
    expect(JSON.parse(listed.stdout).ids).toEqual([
      "gemini-helium", "gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "gemini-3.8-flash",
    ]);

    const down = createGeminiFixture(() => textTurnResponse("unused"), { modelListStatus: 500 });
    const fallback = await runFx(["models", "--json"], { cwd: down.workspace, env: { ...down.env, ...env }, timeoutMs: TIMEOUT });
    expect(JSON.parse(fallback.stdout).ids).toEqual([
      "gemini-helium", "gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen", "gemini-3.5-flash-lite",
    ]);
  }, TIMEOUT);

  test("a saved gemini-4-hydrogen stays the model of new chats", async () => {
    const f = createGeminiFixture(() => textTurnResponse("SAVED_OK"), { modelList: HELIUM_LIST });
    writeFileSync(join(f.fxHome, "settings.json"), JSON.stringify({ provider: "google", models: { google: "gemini-4-hydrogen" } }));
    const result = await runFx(["ask", "--effort", "xhigh", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
    if (result.code !== 0) throw new Error(result.stdout + result.stderr);
    expect(f.requests).toHaveLength(1);
    expect(f.requests[0]!.body.model).toBe("gemini-4-hydrogen");
    expect(f.requests[0]!.body.generation_config.thinking_level).toBe("xhigh");
  }, TIMEOUT);

  test("an account without gemini-helium gets an error that names a model it has and how to switch, and fx picks no other model", async () => {
    // FAKE_MODEL_LIST names no Helium.
    const f = createGeminiFixture((request) =>
      request.body.model === "gemini-helium" ? Response.json(MODEL_NOT_FOUND, { status: 404 }) : textTurnResponse("HYDROGEN_OK"));
    const opts = { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT };
    const refused = await runFx(["ask", "--provider", "google", "--no-save", "hello"], opts);
    expect(refused.code).toBe(1);
    expect(refused.stderr).toContain(
      "The model gemini-helium is not available on this Google account (HTTP 404). Use gemini-4-hydrogen instead: type /model gemini-4-hydrogen, or start fx with --model gemini-4-hydrogen.",
    );
    expect(f.requests.map((request) => request.body.model)).toEqual(["gemini-helium"]);

    const named = await runFx(["ask", "--provider", "google", "--model", "gemini-4-hydrogen", "--no-save", "hello"], opts);
    expect(named.code).toBe(0);
    expect(named.stdout).toContain("HYDROGEN_OK");

    // An account whose list has no Hydrogen reads of a model it does have.
    const carbon = createGeminiFixture(() => Response.json(MODEL_NOT_FOUND, { status: 404 }), {
      modelList: { models: [{ name: "models/gemini-4-carbon", supportedGenerationMethods: ["generateContent"], thinking: true }] },
    });
    const other = await runFx(["ask", "--provider", "google", "--no-save", "hello"], { cwd: carbon.workspace, env: carbon.env, timeoutMs: TIMEOUT });
    expect(other.stderr).toContain("Use gemini-4-carbon instead: type /model gemini-4-carbon,");

    // One that lists only a model fx does not know still reads how to find it.
    const unknown = createGeminiFixture(() => Response.json(MODEL_NOT_FOUND, { status: 404 }), {
      modelList: { models: [{ name: "models/gemini-9-test", supportedGenerationMethods: ["generateContent"] }] },
    });
    const look = await runFx(["ask", "--provider", "google", "--no-save", "hello"], { cwd: unknown.workspace, env: unknown.env, timeoutMs: TIMEOUT });
    expect(look.stderr).toContain("Type /model to pick a model this account has, or run fx models to see them.");
  }, TIMEOUT);

  test("an account without gemini-helium reads the same advice when the message names an effort or holds an image", async () => {
    const image = join(import.meta.dir, "fixtures/placeholder-logo.png");
    for (const args of [["--effort", "minimal"], ["--image", image], ["--effort", "xhigh", "--image", image]]) {
      const f = createGeminiFixture(() => Response.json(MODEL_NOT_FOUND, { status: 404 }));
      const result = await runFx(["ask", "--provider", "google", "--no-save", ...args, "hello"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
      expect(result.code).toBe(1);
      expect(result.stderr).toContain("Use gemini-4-hydrogen instead: type /model gemini-4-hydrogen,");
      // fx sends an image only to a model the account's list has.
      if (args.includes("--image")) {
        expect(result.stderr).toContain("This account's model list does not have gemini-helium.");
        expect(f.requests).toHaveLength(0);
      } else {
        expect(f.requests.map((request) => request.body.model)).toEqual(["gemini-helium"]);
      }
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI an account without gemini-helium goes on with the same message once the person switches", async () => {
    const f = createGeminiFixture((request) =>
      request.body.model === "gemini-helium" ? Response.json(MODEL_NOT_FOUND, { status: 404 }) : textTurnResponse("HYDROGEN_WENT_ON"));
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN), cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "google" }, width: 120, height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("ONLY_ONCE please.");
      await session.waitForPane((pane) => pane.replace(/\s+/g, " ").includes("type /model gemini-4-hydrogen"), TIMEOUT);
      await session.sendText("/model gemini-4-hydrogen");
      // /model asks for the effort before it switches.
      await session.waitForPane((pane) => /^ +default$/m.test(pane), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("HYDROGEN_WENT_ON", TIMEOUT);
      expect(f.requests.map((request) => request.body.model)).toEqual(["gemini-helium", "gemini-4-hydrogen"]);
      expect(f.requests[1]!.rawBody.split("ONLY_ONCE")).toHaveLength(2);
    } finally {
      await session.kill();
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI with no saved model runs gemini-helium at the level /effort picks", async () => {
    const f = createGeminiFixture((_request, index) => textTurnResponse(`HELIUM_TUI_${index + 1}`), { modelList: HELIUM_LIST });
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google" },
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("First turn.");
      await session.waitForReplyAndTurnEnd("HELIUM_TUI_1", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/effort minimal");
      await session.waitForPane((pane) => /effort (set to )?minimal/i.test(pane.replace("/effort minimal", "")), TIMEOUT);
      await session.sendText("Second turn.");
      await session.waitForReplyAndTurnEnd("HELIUM_TUI_2", TIMEOUT);
      expect(f.requests.map((request) => request.body.model)).toEqual(["gemini-helium", "gemini-helium"]);
      expect(f.requests.map((request) => request.body.generation_config?.thinking_level)).toEqual([undefined, "minimal"]);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
    } finally {
      await session.kill();
    }
  }, TIMEOUT);
  describe("a refused request with a new image", () => {
    const refused = (code: string, message: string, status = 400) => () => Response.json({ error: { code, message } }, { status });
    const streamed = (event: Record<string, unknown>) => () => sseResponse([
      ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_refused", status: "in_progress", object: "interaction", model: MODEL } }],
      [String(event.event_type), event],
    ]);
    const BLOCKED = "Request blocked due to safety violations (harmful content). Please modify your input and retry.";
    const NAMED = "The provider refused a request with 1 new image, so fx sent it again without the image.";
    const UNCLEAR = "The request failed, so fx tried again without the new image.";
    const cases: { name: string; refuse: () => Response; always?: boolean; sent: boolean[]; notice?: string }[] = [
      { name: "names the image", refuse: refused("invalid_request", "Image input modality is not enabled for this model."), sent: [true, false], notice: NAMED },
      { name: "names the image's type", refuse: refused("invalid_request", "Unsupported MIME type: image/png"), sent: [true, false], notice: NAMED },
      { name: "names no cause", refuse: refused("invalid_request", "Request contains an invalid argument."), sent: [true, false], notice: UNCLEAR },
      { name: "names no cause each time", refuse: refused("invalid_request", "Request contains an invalid argument."), always: true, sent: [true, false], notice: UNCLEAR },
      { name: "has no JSON", refuse: () => new Response("bad request", { status: 400 }), sent: [true, false], notice: UNCLEAR },
      { name: "names the thinking level", refuse: refused("invalid_request", "Invalid value for thinking_level: high"), sent: [true] },
      { name: "names an unknown parameter", refuse: refused("parameter_unknown", "Unknown parameter: generation_config.mystery"), sent: [true] },
      { name: "names a missing model", refuse: refused("model_not_found", "The specified model was not found.", 404), sent: [true] },
      { name: "is a safety block", refuse: refused("safety", BLOCKED), sent: [true] },
      { name: "is a safety block of image output", refuse: refused("image_safety", "Safety violations blocked image generation."), sent: [true] },
      { name: "blocks the input", refuse: refused("prohibited_content", "Input blocked: prohibited content in the image."), sent: [true] },
      { name: "is a safety block in the stream", refuse: streamed({ event_type: "error", error: { code: "safety", message: BLOCKED } }), sent: [true] },
      {
        name: "is a safety block in a failed interaction",
        refuse: streamed({ event_type: "interaction.completed", interaction: { id: "int_refused", status: "failed", errors: [{ code: "image_other", message: BLOCKED }] } }),
        sent: [true],
      },
    ];
    for (const { name, refuse, always, sent, notice } of cases) {
      test(`that ${name} ${sent.length > 1 ? "goes again once without the image" : "keeps the image and is not resent for it"}`, async () => {
        const f = createGeminiFixture((_request, index) => (index === 0 || always ? refuse() : textTurnResponse("RESENT_OK")));
        const image = join(f.workspace, "logo.png");
        writeFileSync(image, readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png")));
        const result = await runFx(
          ["ask", "--provider", "google", "--model", MODEL, "--no-save", "--image", image, "whats this ?"],
          { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
        );
        expect(f.requests.map((request) => request.rawBody.includes('"type":"image"'))).toEqual(sent);
        for (const text of [NAMED, UNCLEAR]) {
          if (text === notice) expect(result.stderr).toContain(text);
          else expect(result.stderr).not.toContain(text);
        }
        expect(result.code).toBe(sent.length > 1 && !always ? 0 : 1);
        if (result.code === 0) expect(result.stdout).toContain("RESENT_OK");
        const resent = f.requests[1]?.rawBody ?? "";
        if (notice === NAMED) expect(resent).toContain("[Image #1 not sent: the provider refused a request that carried it.]");
        if (notice === UNCLEAR) {
          expect(resent).toContain("[Image #1 not sent: a request with it failed, so fx sent this one without it.]");
          expect(resent).not.toContain("refused");
        }
      }, TIMEOUT);
    }

    for (const { how, refuse } of [
      { how: "as HTTP 400", refuse: refused("invalid_request", "The input token count (1200000) exceeds the maximum number of tokens allowed (1048576).") },
      { how: "in the stream", refuse: streamed({ event_type: "error", error: { code: "invalid_request", message: "The input token count (1200000) exceeds the maximum number of tokens allowed (1048576)." } }) },
    ]) {
      test(`because the chat is too long, ${how}, makes the chat shorter and keeps the image`, async () => {
        let last = false;
        let refusals = 0;
        const f = createGeminiFixture((request) => {
          if (!last && request.body.input.at(-1).type === "user_input") {
            const turn = f.requests.length;
            return functionCallReply({ model: MODEL, id: `int_read_${turn}`, callId: `read_${turn}`, name: "read_file", signature: `sig-${turn}`, args: { path: "big.txt" } });
          }
          if (!last) return textTurnResponse("Read.");
          if (!request.rawBody.includes('"type":"image"')) return textTurnResponse("Earlier turns, in short.");
          refusals += 1;
          return refusals === 1 ? refuse() : textTurnResponse("SHORT_OK");
        });
        writeFileSync(join(f.workspace, "big.txt"), "A line of an early file.\n".repeat(2000));
        const opts = { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT };
        const base = ["ask", "--provider", "google", "--model", MODEL, "--json"];
        const first = await runFx([...base, "Turn 1"], opts);
        const session = JSON.parse(first.stdout).session_id;
        for (let turn = 2; turn <= 4; turn += 1) await runFx([...base, "--resume", session, `Turn ${turn}`], opts);
        last = true;
        const before = f.requests.length;
        const image = join(import.meta.dir, "fixtures/placeholder-logo.png");
        const result = await runFx([...base, "--resume", session, "--image", image, "LAST_QUESTION"], opts);
        if (result.code !== 0) throw new Error(result.stdout + result.stderr);
        expect(JSON.parse(result.stdout).final_output).toBe("SHORT_OK");
        const turns = f.requests.slice(before).filter((request) => request.rawBody.includes('"type":"image"'));
        expect(turns).toHaveLength(2);
        expect(turns[1]!.rawBody.length).toBeLessThan(turns[0]!.rawBody.length);
        expect(turns[0]!.rawBody).not.toContain("Earlier turns, in short.");
        expect(turns[1]!.rawBody).toContain("Earlier turns, in short.");
        expect(turns[1]!.rawBody).toContain("LAST_QUESTION");
        for (const text of [NAMED, UNCLEAR]) expect(result.stderr).not.toContain(text);
        expect(turns[1]!.rawBody).not.toContain("not sent");
      }, TIMEOUT * 2);
    }

    test("in a random, cut, or split reply never crashes fx, leaks the key, or blames an image Google did not name", async () => {
      const seed = 7496;
      const image = join(import.meta.dir, "fixtures/placeholder-logo.png");
      const messages = [
        "Image input modality is not enabled for this model.", "Request contains an invalid argument.", "Invalid value for thinking_level: high",
        "Input blocked: jailbreak.", "Das ging schief: \u4e16\u754c \u{1f680} \u0000\u001b[31m", "",
      ];
      const codes = ["invalid_request", "safety", "image_safety", "parameter_unknown", "something_new", 400, null];
      const one = async (run: number) => {
        // mulberry32, so a failing run repeats from its number.
        let state = seed + run * 7919;
        const random = (below: number) => {
          state = (state + 0x6d2b79f5) | 0;
          let t = Math.imul(state ^ (state >>> 15), 1 | state);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) % below;
        };
        const pick = <T,>(values: readonly T[]): T => values[random(values.length)]!;
        let named = false;
        const f = createGeminiFixture(() => {
          const message = pick(messages);
          named ||= message.startsWith("Image input");
          const error = { code: pick(codes), message: `${message} ${TEST_API_KEY}` };
          const http = random(2) === 0;
          let bytes = Buffer.from(http ? JSON.stringify({ error }) : formatSse([
            ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_random", status: "in_progress", object: "interaction", model: MODEL } }],
            ...(random(2) ? [["error", { event_type: "error", error }] as SseEvent] : []),
            ["step.start", { event_type: "step.start", index: 0, step: { type: pick(["model_output", "thought", "something_new"]) } }],
            ["step.delta", { event_type: "step.delta", index: 0, delta: { type: pick(["text", "something_new"]), text: "\u4e16\u754c \u{1f680}" } }],
            ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_random", status: pick(["completed", "failed", "something_new"]), errors: [error] } }],
          ]));
          if (random(2)) bytes = bytes.subarray(0, random(bytes.length + 1));
          if (random(4) === 0) bytes[random(Math.max(1, bytes.length))] = random(256);
          const sizes = [1, 2, 3, 7, 64, 1024];
          const body = new ReadableStream({
            start(controller) {
              for (let at = 0; at < bytes.length;) {
                const size = pick(sizes);
                controller.enqueue(bytes.subarray(at, at + size));
                at += size;
              }
              controller.close();
            },
          });
          return new Response(body, { status: http ? pick([400, 404, 409, 413, 422]) : 200, headers: { "content-type": http ? "application/json" : "text/event-stream" } });
        });
        const result = await runFx(["ask", "--provider", "google", "--model", MODEL, "--image", image, "whats this ?"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT });
        const shown = result.stdout + result.stderr;
        const saved = collectFilesRecursively(f.fxHome).map((path) => readFileSync(path, "latin1")).join("");
        return {
          run,
          ended: result.code === 0 || result.code === 1,
          crashed: /panic|Segmentation/.test(shown),
          leaked: (shown + saved).includes(TEST_API_KEY),
          blamed: !named && shown.includes(NAMED),
          tooMany: f.requests.length > 4,
        };
      };
      const good = { ended: true, crashed: false, leaked: false, blamed: false, tooMany: false };
      for (let run = 0; run < 90; run += 3) {
        for (const { run: number, ...outcome } of await Promise.all([one(run), one(run + 1), one(run + 2)])) {
          expect({ number, ...outcome }).toEqual({ number, ...good });
        }
      }
    }, TIMEOUT * 2);

    test("that Google calls too large goes again with fewer images", async () => {
      const f = createGeminiFixture((_request, index) => index === 0
        ? refused("invalid_request", "Request payload size exceeds the limit: 20971520 bytes.")()
        : textTurnResponse("SMALLER_OK"));
      const image = join(f.workspace, "logo.png");
      writeFileSync(image, readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png")));
      const result = await runFx(
        ["ask", "--provider", "google", "--model", MODEL, "--no-save", "--image", image, "whats this ?"],
        { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
      );
      expect(result.code).toBe(0);
      expect(result.stdout).toContain("SMALLER_OK");
      expect(f.requests.map((request) => request.rawBody.includes('"type":"image"'))).toEqual([true, false]);
      expect(result.stderr).not.toContain("refused");
    }, TIMEOUT);
  });

  test("counts thought tokens in the output, so a cut reply whose tool call never arrived gets the tool-call note", async () => {
    // Google sends a function call only once it is whole, so a reply cut while
    // it wrote one shows only its preamble, and only the usage counts the call.
    const cutReply = () => sseResponse([
      ["interaction.created", {
        event_type: "interaction.created",
        interaction: { id: "int_cut_1", status: "in_progress", object: "interaction", model: MODEL },
      }],
      ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
      ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text: "I'll write numbers.txt in one call." } }],
      ["step.stop", { event_type: "step.stop", index: 0 }],
      ["interaction.completed", {
        event_type: "interaction.completed",
        interaction: { id: "int_cut_1", status: "incomplete", usage: { total_input_tokens: 100, total_output_tokens: 4000, total_thought_tokens: 6000 } },
      }],
      ["done", "[DONE]"],
    ]);
    const f = createGeminiFixture((_req, index) => (index === 0 ? cutReply() : textTurnResponse("Done in steps.")));

    const result = await runFx(
      ["ask", "--json", "--provider", "google", "--model", MODEL, "--no-save", "Write numbers.txt"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    const json = JSON.parse(result.stdout.trim());
    expect(json.final_output).toBe("Done in steps.");
    expect(json.usage.output_tokens).toBe(4000 + 6000 + 6);
    expect(f.requests).toHaveLength(2);
    expect(f.requests[1]!.rawBody).toContain("before its tool call was complete, so fx did not run it.");
    expect(f.requests[1]!.rawBody).not.toContain("Continue exactly where it stopped");
    expect(result.stderr).toContain("before its tool call was complete. Asking the model to do it in smaller steps");
  }, TIMEOUT);

  test("replays signed thought step in order across a read_file tool call", async () => {
    const f = createGeminiFixture((_req, index) => {
      if (index === 0) {
        return thoughtAndToolCallResponse({
          interactionId: "int_tool_1",
          thoughtSignature: "sig-1",
          thoughtSummary: "Inspecting note.txt first.",
          callId: "call_read_1",
          toolName: "read_file",
          args: { path: "note.txt" },
        });
      }
      return textTurnResponse("Read note.txt successfully.", { interactionId: "int_tool_2" });
    });

    writeFileSync(join(f.workspace, "note.txt"), "gemini-tool-note-contents\n");

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Read note.txt"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    expect(result.code).toBe(0);
    expect(result.stdout).toContain("Read note.txt successfully.");
    expect(f.requests).toHaveLength(2);

    const input = f.requests[1]!.body.input;
    expect(Array.isArray(input)).toBe(true);
    expect(input).toHaveLength(4);

    expect(input[0].type).toBe("user_input");
    expect(JSON.stringify(input[0].content)).toContain("Read note.txt");

    expect(input[1]).toEqual({
      type: "thought",
      signature: "sig-1",
      summary: [{ type: "text", text: "Inspecting note.txt first." }],
    });

    expect(input[2].type).toBe("function_call");
    expect(input[2].id).toBe("call_read_1");
    expect(input[2].name).toBe("read_file");

    expect(input[3].type).toBe("function_result");
    expect(input[3].call_id).toBe("call_read_1");
    expect(input[3].name).toBe("read_file");
    expect(input[3].is_error).toBe(false);
    expect(JSON.stringify(input[3].result)).toContain("gemini-tool-note-contents");
  }, TIMEOUT);

  test("replays signed thought step after resuming a saved session without leaking the API key", async () => {
    const f = createGeminiFixture((_req, index) => {
      if (index === 0) {
        return textTurnResponse("First saved answer.", {
          interactionId: "int_save_1",
          thought: { signature: "sig-2", summary: "Reasoning on first saved turn." },
        });
      }
      return textTurnResponse("Resumed answer.", { interactionId: "int_save_2" });
    });

    const first = await runFx(
      ["ask", "--provider", "google", "--json", "First saved prompt"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );
    expect(first.code).toBe(0);
    const saved = JSON.parse(first.stdout);
    expect(saved.final_output).toBe("First saved answer.");
    expect(typeof saved.session_id).toBe("string");
    expect(saved.session_id.length).toBeGreaterThan(0);

    const resumed = await runFx(
      ["ask", "--provider", "google", "--resume", saved.session_id, "Follow-up after resume"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );
    expect(resumed.code).toBe(0);
    expect(resumed.stdout).toContain("Resumed answer.");
    expect(f.requests).toHaveLength(2);

    const resumedInput = f.requests[1]!.body.input;
    expect(resumedInput.map((step: any) => step.type)).toEqual([
      "user_input",
      "thought",
      "model_output",
      "user_input",
    ]);
    expect(resumedInput[1]).toEqual({
      type: "thought",
      signature: "sig-2",
      summary: [{ type: "text", text: "Reasoning on first saved turn." }],
    });
    expect(JSON.stringify(resumedInput[2].content)).toContain("First saved answer.");
    expect(JSON.stringify(resumedInput[3].content)).toContain("Follow-up after resume");

    const fxHomeFiles = collectFilesRecursively(f.fxHome);
    const sessionFiles = fxHomeFiles.filter((file) => file.includes("/sessions/"));
    expect(sessionFiles.length).toBeGreaterThan(0);
    for (const file of fxHomeFiles) {
      expect(readFileSync(file, "utf8")).not.toContain(TEST_API_KEY);
    }
  }, TIMEOUT);

  test("429 daily-limit reply with RetryInfo exits non-zero, names model and resets in, with no upgrade link", async () => {
    const f = createGeminiFixture(() =>
      Response.json(
        {
          error: {
            code: "too_many_requests",
            message:
              "You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps. Your daily limit refreshes in 5 hours, 18 minutes. Until then, you can switch to other models.",
            details: [
              {
                "@type": "type.googleapis.com/google.rpc.RetryInfo",
                retryDelay: "19104s",
              },
            ],
          },
        },
        { status: 429 },
      ),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Trigger daily limit"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    expect(result.code).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    const combined = `${result.stderr}\n${result.stdout}`;
    expect(combined).toContain(MODEL);
    expect(combined).toContain("resets in");
    expect(combined).not.toContain("one.google.com");
    expect(combined.toLowerCase()).not.toContain("upgrade");
  }, TIMEOUT);

  test("a refusal that quotes the API key across its detail's cut shows none of the key's bytes", async () => {
    // fx shows the refusal's first 256 bytes. The key starts at byte 239, so
    // the cut keeps its first 17 bytes.
    const keyStart = 239;
    const kept = 256 - keyStart;
    const message = `${"x".repeat(keyStart - 1)} ${TEST_API_KEY} ${"y".repeat(40)}`;
    const f = createGeminiFixture(() =>
      Response.json({ error: { code: 403, message, status: "PERMISSION_DENIED" } }, { status: 403 }),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--json", "--no-save", "Trigger the refusal"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    const combined = `${result.stdout}\n${result.stderr}`;
    expect(result.code, combined).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    expect(f.requests[0]!.headers.get("x-goog-api-key")).toBe(TEST_API_KEY);
    // The cut shows the key's first bytes as asterisks, as a whole key's mask shows them.
    expect(combined).toContain(`Google refused this Gemini API key (HTTP 403). x`);
    expect(combined).toContain(`x ${"*".repeat(kept)}`);
    expect(combined).not.toContain(TEST_API_KEY.slice(0, 8));
  }, TIMEOUT);

  test("a plain-text refusal that quotes the API key across its 8 KiB parse bound shows none of the key's bytes", async () => {
    // fx parses the first 8192 bytes of a refusal. The key starts at byte
    // 8185, so the bound splits it and leaves all of it out, and only spaces
    // are left.
    const keyStart = 8192 - 7;
    const f = createGeminiFixture(() =>
      new Response(`${" ".repeat(keyStart)}${TEST_API_KEY}`, {
        status: 403,
        headers: { "content-type": "text/plain" },
      }),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Trigger the refusal"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    const combined = `${result.stdout}\n${result.stderr}`;
    expect(result.code, combined).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    expect(combined).toContain(`Google refused this Gemini API key (HTTP 403).\n`);
    expect(combined).not.toContain("*");
    expect(combined).not.toContain(TEST_API_KEY.slice(0, 4));
  }, TIMEOUT);

  test("a plain-text refusal that quotes a key fx does not hold across its 8 KiB parse bound shows none of that key's bytes", async () => {
    // The key starts at byte 8185, so the bound keeps its first 7 bytes: too
    // few for a mask to find it whole, and the bound adds no cut marker.
    const keyStart = 8192 - 7;
    const other = "AIzaE2eOther0123456789abcdefghijklmnopq";
    const f = createGeminiFixture(() =>
      new Response(`${" ".repeat(keyStart)}${other}`, {
        status: 403,
        headers: { "content-type": "text/plain" },
      }),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Trigger the refusal"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    const combined = `${result.stdout}\n${result.stderr}`;
    expect(result.code, combined).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    expect(combined).toContain(`Google refused this Gemini API key (HTTP 403).\n`);
    expect(combined).not.toContain("AIzaE2e");
  }, TIMEOUT);

  test("a refusal that quotes a key with a trailing space JSON-escaped shows none of the key's bytes", async () => {
    // The escape hides the key from the mask of the raw body; the parse
    // decodes it, trailing space and all, and the message is masked before
    // its trim takes that space.
    const key = "AIza-hostile-key-0123456789abcdef ";
    const f = createGeminiFixture(() =>
      new Response(`{"error":{"code":403,"message":"refused \\u0041Iza-hostile-key-0123456789abcdef ","status":"PERMISSION_DENIED"}}`, {
        status: 403,
        headers: { "content-type": "application/json" },
      }),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Trigger the refusal"],
      { cwd: f.workspace, env: { ...f.env, GEMINI_API_KEY: key }, timeoutMs: TIMEOUT },
    );

    const combined = `${result.stdout}\n${result.stderr}`;
    expect(result.code, combined).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    expect(combined).toContain(`Google refused this Gemini API key (HTTP 403). refused ${"*".repeat(key.length)}`);
    expect(pieceOfKey(combined, key), combined).toBeNull();
  }, TIMEOUT);

  test("a daily-limit reply that quotes a key with a space shows none of the key's bytes", async () => {
    // fx reads a model name out of the message, which ends at a space, so it
    // would cut such a key in half; the body is masked first.
    const key = "AIza-hostile kqx-0123456789abcdef";
    const f = createGeminiFixture(() =>
      Response.json({ error: { message: `You've reached today's limit for ${key}` } }, { status: 429 }),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--no-save", "Trigger daily limit"],
      { cwd: f.workspace, env: { ...f.env, GEMINI_API_KEY: key }, timeoutMs: TIMEOUT },
    );

    const combined = `${result.stdout}\n${result.stderr}`;
    expect(result.code, combined).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    expect(combined).toContain("Daily limit reached");
    expect(pieceOfKey(combined, key), combined).toBeNull();
  }, TIMEOUT);

  test("stream closing before interaction.completed fails without returning partial text as a final answer", async () => {
    const partialText = "PARTIAL_STREAM_TEXT_NOT_FINAL";
    const f = createGeminiFixture(() =>
      sseResponse([
        ["interaction.created", {
          event_type: "interaction.created",
          interaction: { id: "int_cut_1", status: "in_progress", object: "interaction", model: MODEL },
        }],
        ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
        ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text: partialText } }],
      ]),
    );

    const result = await runFx(
      ["ask", "--provider", "google", "--json", "--no-save", "Cut the stream early"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    expect(result.code).not.toBe(0);
    expect(f.requests).toHaveLength(1);
    const parsed = JSON.parse(result.stdout);
    expect(parsed.exit_code).not.toBe(0);
    expect(parsed.final_output).toBe("");
    expect(parsed.error).toBe("IncompleteStream");
  }, TIMEOUT);

  test("--effort minimal on gemini-4-hydrogen, which does not list it, is refused before any request", async () => {
    const f = createGeminiFixture(() => textTurnResponse("Effort fallback answer."));

    const result = await runFx(
      ["ask", "--provider", "google", "--model", MODEL, "--effort", "minimal", "--no-save", "Check effort"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    // fx would send the lowest listed level in its place, so it says so instead.
    expect(result.code).toBe(2);
    expect(result.stderr).toContain(`fx ask: Reasoning effort "minimal" is not available for model "${MODEL}" (available: `);
    expect(f.requests).toHaveLength(0);
  }, TIMEOUT);

  test("auto-mode safety review asks gemini-3.8-flash without a synthetic pending function call", async () => {
    const unsignedCalls: string[] = [];
    let turn = 0;
    const f = createGeminiFixture((req) => {
      const unsigned = unsignedFunctionCallError(req.body);
      if (unsigned) {
        unsignedCalls.push(unsigned);
        return unsignedFunctionCallResponse(unsigned);
      }
      if (isPermissionReviewRequest(req.body)) {
        return functionCallReply({
          model: req.body.model,
          id: "int_review_1",
          callId: "call_decision_1",
          name: "permission_decision",
          args: { decision: "clear", rationale: "The user asked for this file." },
        });
      }
      turn += 1;
      if (turn === 1) {
        return thoughtAndToolCallResponse({
          interactionId: "int_review_turn_1",
          thoughtSignature: "sig-review-turn",
          thoughtSummary: "Writing proof.txt as asked.",
          callId: "call_shell_1",
          toolName: "shell",
          args: { action: "run", command: "sh -c 'echo reviewed > proof.txt'" },
        });
      }
      return textTurnResponse("The review cleared the command.", { interactionId: "int_review_turn_2" });
    });

    const result = await runFx(
      ["ask", "--provider", "google", "--permission-mode", "auto", "--no-save", "Create proof.txt"],
      { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT },
    );

    expect(unsignedCalls).toEqual([]);
    expect(result.code).toBe(0);
    expect(result.stdout).toContain("The review cleared the command.");
    expect(readFileSync(join(f.workspace, "proof.txt"), "utf8").trim()).toBe("reviewed");

    const reviews = f.requests.filter((req) => isPermissionReviewRequest(req.body));
    expect(reviews).toHaveLength(1);
    const review = reviews[0]!;
    expect(review.path).toBe("/v1beta/interactions");
    expect(review.headers.get("x-goog-api-key")).toBe(TEST_API_KEY);
    expect(review.body.model).toBe("gemini-3.8-flash");
    const { before, call } = pendingCallSteps(review.body);
    expect(before).toBeUndefined();
    expect(call).toBeUndefined();
    expect(JSON.stringify(review.body)).not.toContain("skip_thought_signature_validator");
  }, TIMEOUT);

  test("a proxy that rejects the safety review's credentials holds the call without a retry", async () => {
    const f = createGeminiFixture(() => textTurnResponse("never reached"));
    const caDir = mkdtempSync(join(f.root, "ca-"));
    const pki = makePrivateCa(caDir, "DNS:generativelanguage.googleapis.com");
    const proxyPassword = "fixture-407-proxy-secret";
    const marker = join(f.workspace, "proof.txt");
    const tracePath = join(f.root, "trace.log");
    let reviewsReachedServer = 0;
    let turns = 0;
    let proxy: Awaited<ReturnType<typeof startRefusingConnectProxy>> | undefined;

    // The real Gemini host name, answered by a local TLS server the proxy
    // tunnels to: only this run's proxy reaches it, because it answers for the
    // name, and nothing here touches the internet.
    const gemini = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      tls: { cert: pki.cert, key: pki.key },
      async fetch(request) {
        const url = new URL(request.url);
        if (request.method !== "POST" || url.pathname !== "/v1beta/interactions") return new Response("not found", { status: 404 });
        const body = await request.json();
        if (isPermissionReviewRequest(body)) {
          reviewsReachedServer += 1;
          return functionCallReply({
            model: body.model ?? "gemini-3.8-flash",
            id: `int_review_${reviewsReachedServer}`,
            callId: `call_decision_${reviewsReachedServer}`,
            name: "permission_decision",
            args: { decision: "clear", rationale: "The user asked for this file." },
          });
        }
        turns += 1;
        if (turns === 1) {
          // Refuse the tunnel the safety review opens next.
          proxy!.refuseNextTunnel();
          return functionCallReply({
            model: MODEL,
            id: "int_407_turn_1",
            callId: "call_shell_407",
            name: "shell",
            signature: "sig-407-turn",
            args: { action: "run", command: `sh -c 'echo reviewed > ${marker}'` },
          });
        }
        return textTurnResponse("The review was unavailable, so the command was held.", { interactionId: `int_407_turn_${turns}` });
      },
    });
    servers.push(gemini);
    proxy = await startRefusingConnectProxy(gemini.port!);

    try {
      const result = await runFx(
        ["ask", "--provider", "google", "--model", MODEL, "--permission-mode", "auto", "--no-save", "Create proof.txt"],
        {
          cwd: f.workspace,
          env: {
            ...f.env,
            // No test base URL: fx targets the real Gemini host name, which
            // only this run's proxy reaches, because it answers for it.
            FX_TEST_GEMINI_BASE_URL: undefined,
            // This run's proxy is the only one: another proxy name would win
            // over `HTTPS_PROXY`, and a bypass would reach the real host.
            https_proxy: undefined,
            HTTP_PROXY: undefined,
            http_proxy: undefined,
            ALL_PROXY: undefined,
            all_proxy: undefined,
            NO_PROXY: undefined,
            no_proxy: undefined,
            HTTPS_PROXY: `http://proxyuser:${proxyPassword}@${proxy.url.slice("http://".length)}`,
            SSL_CERT_FILE: pki.caPath,
            FX_DEBUG_REVIEW_RECORD: "1",
            FX_TRACE: "1",
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "permission",
          },
          timeoutMs: TIMEOUT,
        },
      );
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      // Exactly one review attempt, and the proxy refused it once.
      const records = readdirSync(join(f.fxHome, "review-records"))
        .flatMap((name) => readFileSync(join(f.fxHome, "review-records", name), "utf8").split("\n"))
        .filter((line) => line.trim().length > 0)
        .map((line) => JSON.parse(line));
      expect(records.map((record) => record.result)).toEqual(["permanent_failure"]);
      expect(proxy.seen.refusals).toBe(1);
      expect(proxy.seen.targets).toContain("CONNECT generativelanguage.googleapis.com:443 HTTP/1.1");
      expect(reviewsReachedServer).toBe(0);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=auto_review_transport result=failed kind=rejected reason=transport_error error=ProxyAuthenticationRequired");
      expect(trace).not.toContain("auto_review_transport_retry");
      // Held, never run, and the proxy's password is nowhere.
      expect(existsSync(marker)).toBe(false);
      const shown = [result.stdout, result.stderr, trace, JSON.stringify(records)].join("\n");
      expect(shown).not.toContain(proxyPassword);
      expect(shown).not.toContain(Buffer.from(`proxyuser:${proxyPassword}`).toString("base64"));
    } finally {
      proxy.close();
      rmSync(caDir, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI a subagent at its daily limit goes on at once on the model the person picks", async () => {
    // The limit resets in a day, so only the pick can send the request again
    // before the test ends.
    const dailyLimit = () => Response.json(
      {
        error: {
          code: "too_many_requests",
          message: "You've reached today's limit for gemini-4-hydrogen. Your daily limit refreshes in 24 hours. Until then, you can switch to other models.",
          details: [{ "@type": "type.googleapis.com/google.rpc.RetryInfo", retryDelay: "86400s" }],
        },
      },
      { status: 429 },
    );
    const payerModels: string[] = [];
    let mainCalls = 0;
    const f = createGeminiFixture((req) => {
      if (req.rawBody.includes("You are the subagent") && req.rawBody.includes("payer")) {
        payerModels.push(req.body.model);
        return payerModels.length === 1 ? dailyLimit() : textTurnResponse("PAYER_DONE", { interactionId: "int_payer_done" });
      }
      mainCalls += 1;
      if (mainCalls === 1) {
        return functionCallReply({
          model: MODEL,
          id: "int_main_spawn",
          callId: "call_payer",
          name: "subagent",
          signature: "sig-main-spawn",
          args: { request: { action: "message", agent: "payer", message: "PAYER_TASK" } },
        });
      }
      return textTurnResponse(`MAIN_DONE_${mainCalls}`, { interactionId: `int_main_${mainCalls}` });
    });
    const stderrPath = join(f.root, "subagent-daily-limit-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Start the payer.");
      // The subagent's own daily-limit picker, lent to the screen.
      const question = await session.waitForText("Switch to another model", TIMEOUT);
      expect(payerModels).toEqual([MODEL]);
      const digit = /(\d)\)\s+Switch to another model/.exec(question)?.[1];
      expect(digit).toBeDefined();
      await session.sendKeys(digit!);
      await session.waitForText("gemini-4-carbon", TIMEOUT);
      await session.sendLiteral("carbon");
      await session.sendKeys("Enter");
      // The picker's second stage: the effort, kept at its default.
      await session.waitForPane((pane) => pane.includes("medium") && pane.includes("high"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForPane(() => payerModels.length >= 2, TIMEOUT);
      // The pick sends the request at once, on the picked model, not at the
      // reset on the model that hit the limit.
      expect(payerModels).toEqual([MODEL, "gemini-4-carbon"]);
      await session.waitForText("payer finished", TIMEOUT);
    } catch (err) {
      console.error(await session.captureFullScrollback());
      throw err;
    } finally {
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("TUI a subagent at its daily limit tells its parent once, and names the daily limit", async () => {
    const dailyLimit = () => Response.json(
      { error: { code: "too_many_requests", message: "You've reached today's limit for gemini-4-hydrogen." } },
      { status: 429 },
    );
    const mainBodies: string[] = [];
    const f = createGeminiFixture((req) => {
      if (req.rawBody.includes("You are the subagent") && req.rawBody.includes("payer")) return dailyLimit();
      mainBodies.push(req.rawBody);
      if (mainBodies.length === 1) {
        return functionCallReply({
          model: MODEL,
          id: "int_main_spawn",
          callId: "call_payer",
          name: "subagent",
          signature: "sig-main-spawn",
          args: { request: { action: "message", agent: "payer", message: "PAYER_TASK" } },
        });
      }
      return textTurnResponse(`MAIN_DONE_${mainBodies.length}`, { interactionId: `int_main_${mainBodies.length}` });
    });
    const stderrPath = join(f.root, "subagent-daily-limit-note-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google", FX_MODEL: MODEL, FX_PERMISSION_MODE: "full-access" },
      stderrPath,
      width: 120,
      height: 40,
    });
    const tail = "Only the user can continue it";
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Start the payer.");
      await session.waitForText("Usage limit reached for gemini-4-hydrogen", TIMEOUT);
      // Main's first request after the wait reads every note it got for it.
      await session.waitForPane(() => mainBodies.some((body) => body.includes(tail)), TIMEOUT);
      const told = mainBodies.find((body) => body.includes(tail))!;
      expect(told.split(tail).length - 1).toBe(1);
      expect(told).toContain("Usage limit reached");
      expect(told).not.toContain("Out of credits");
    } catch (err) {
      console.error(await session.captureFullScrollback());
      throw err;
    } finally {
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT * 3);

  test.skipIf(!tmuxAvailable())("TUI /model <name> typed before the model list loads waits for it off the input loop, then switches", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("CARBON_OK"), { holdModelList: listHeld });
    const stderrPath = join(f.root, "model-query-stderr.log");
    writeFileSync(stderrPath, "");
    // TmuxSession sets FX_TEST_INPUT_LOOP_NETWORK_GUARD=1, so a request on the
    // input loop ends fx with a panic.
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      // "carbon" names no model id, so fx needs Google's list to resolve it.
      await session.sendText("/model carbon");
      await session.sendLiteral("still typing");
      await session.waitForText("still typing", 5_000);
      releaseList();
      await session.waitForText("Switched to gemini-4-carbon", TIMEOUT);
      await session.sendKeys("C-u");
      await session.sendText("Answer on carbon.");
      await session.waitForReplyAndTurnEnd("CARBON_OK", TIMEOUT);
      expect(f.requests.at(-1)!.body.model).toBe("gemini-4-carbon");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
    } finally {
      releaseList();
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI /model <name> still waiting for the model list is dropped, with a notice, when the person switches to another instance", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("ANSWER_OK"), { holdModelList: listHeld });
    const stderrPath = join(f.root, "model-query-switch-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --instances 2`,
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google" },
      stderrPath,
      width: 120,
      height: 40,
    });
    const switchTo = async (key: "Up" | "Down", shown: string) => {
      await session.sendKeys("C-x");
      await session.waitForText("enter switch", 10_000);
      await session.sendKeys(key);
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes(shown) && !pane.includes("enter switch"), 15_000);
      await session.waitForComposer(15_000);
    };
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/model carbon");
      await session.waitForText("Loading the model list to find carbon.", 5_000);
      // The query was typed for instance 1, so it must not switch instance 2.
      await switchTo("Down", "fx 2/2");
      releaseList();
      await switchTo("Up", "fx 1/2");
      await session.waitForText("Model not changed: you left this chat before the model list loaded. Run /model carbon again.", 5_000);
      await session.sendText("Answer on the first instance.");
      await session.waitForReplyAndTurnEnd("ANSWER_OK", TIMEOUT);
      await switchTo("Down", "fx 2/2");
      await session.sendText("Answer on the second instance.");
      await session.waitForPane(() => f.requests.length === 2, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(f.requests.map((request) => request.body.model)).not.toContain("gemini-4-carbon");
      expect(await session.captureFullScrollback()).not.toContain("Switched to gemini-4-carbon");
    } finally {
      releaseList();
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  /** A fake AI Gateway whose model list waits for `hold`, or always fails. */
  function startHeldGateway(options: { hold?: Promise<void>; fail?: boolean }) {
    const seen = { modelLists: 0 };
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        if (request.method === "GET" && url.pathname.endsWith("/models")) {
          seen.modelLists += 1;
          if (options.fail) return new Response("internal error", { status: 500 });
          if (options.hold) await options.hold;
          return Response.json({ object: "list", data: [{ id: "anthropic/claude-sonnet-4.6", type: "language", tags: ["tool-use"], context_window: 200000, max_tokens: 16384 }] });
        }
        return Response.json({ balance: "0" });
      },
    });
    servers.push(server);
    const baseUrl = `http://127.0.0.1:${server.port}`;
    return { seen, env: { AI_GATEWAY_API_KEY: "vck_fake", FX_GATEWAY_BASE_URL: baseUrl, FX_GATEWAY_CHAT_URL: `${baseUrl}/v1/chat/completions` } };
  }

  /** Pastes `text` and presses Enter, so no completion menu takes the keys. */
  async function pasteCommand(session: TmuxSession, text: string) {
    await session.sendHexBytes(Array.from(Buffer.from(`\x1b[200~${text}\x1b[201~`, "utf8")).map((b) => b.toString(16).padStart(2, "0")));
    await session.waitForText(text, 5_000);
    await session.sendKeys("Enter");
  }

  test.skipIf(!tmuxAvailable())("TUI /model <name> still waiting for AI Gateway's list is dropped, with a notice, when /provider switches to Google", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const gateway = startHeldGateway({ hold: listHeld });
    const f = createGeminiFixture(() => textTurnResponse("GEMINI_OK"));
    const stderrPath = join(f.root, "model-query-provider-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, ...gateway.env },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/model sonnet");
      await session.waitForText("Loading the model list to find sonnet.", 5_000);
      await session.sendText("/provider");
      await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("google"), 5_000);
      await session.sendKeys("Down");
      await session.sendKeys("Right");
      await session.waitForPane((pane) => pane.includes("api-key"), 5_000);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Paste or type a key", 5_000);
      await session.sendText(TEST_API_KEY);
      await session.waitForText("Switched to Google", 10_000);
      await session.waitForPane((pane) => pane.replace(/\s+/g, " ").includes("Model not changed: the chat, provider, or sign-in changed before the model list loaded. Run /model sonnet again."), 5_000);
      releaseList();
      await session.sendText("Answer on Google.");
      await session.waitForReplyAndTurnEnd("GEMINI_OK", TIMEOUT);
      expect(f.requests.at(-1)!.body.model).not.toBe("sonnet");
      expect(await session.captureFullScrollback()).not.toContain("Switched to sonnet");
    } finally {
      releaseList();
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI a model chosen while an older /model <name> waits for the list wins, and the waiting name is dropped", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("CHOSEN_OK"), { holdModelList: listHeld });
    const stderrPath = join(f.root, "model-query-newer-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/model carbon");
      await session.waitForText("Loading the model list to find carbon.", 5_000);
      await pasteCommand(session, "/model gemini-4-hydrogen default");
      await session.waitForText("Switched to gemini-4-hydrogen", 5_000);
      releaseList();
      await session.waitForPane(() => f.modelListRequests.length > 0, 5_000);
      await session.sendText("Answer on the chosen model.");
      await session.waitForReplyAndTurnEnd("CHOSEN_OK", TIMEOUT);
      expect(f.requests.at(-1)!.body.model).toBe("gemini-4-hydrogen");
      expect(await session.captureFullScrollback()).not.toContain("Switched to gemini-4-carbon");
    } finally {
      releaseList();
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("[dev-experiment:hooks] TUI a model chosen while a ConfigChange hook checks it drops the older waiting /model <name> at once", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("UNUSED"), { holdModelList: listHeld });
    const gate = join(f.workspace, "gate-open");
    writeFileSync(join(f.fxHome, "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    mkdirSync(join(f.workspace, ".fx"), { recursive: true });
    // The hook waits for the gate file, then refuses the change.
    writeFileSync(join(f.workspace, ".fx", "hooks.json"), JSON.stringify({
      hooks: { ConfigChange: [{ hooks: [{ type: "command", id: "hold-change", command: `while [ ! -f '${gate}' ]; do sleep 0.05; done; echo 'change refused' >&2; exit 2`, timeout: 30 }] }] },
    }));
    // The person trusts the folder, which turns on its one hook.
    const trusted = await runFx(["hook", "trust", "--json"], { cwd: f.workspace, env: { HOME: f.home, FX_HOME: f.fxHome, AI_AGENT: undefined }, timeoutMs: TIMEOUT });
    expect(trusted.code).toBe(0);
    expect(JSON.parse(trusted.stdout).trusted).toEqual(["hold-change"]);
    const stderrPath = join(f.root, "model-query-hook-stderr.log");
    const tracePath = join(f.root, "model-query-hook-trace.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --fast`,
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "catalog" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/model carbon");
      await session.waitForText("Loading the model list to find carbon.", 5_000);
      await pasteCommand(session, "/model gemini-4-hydrogen default");
      await session.waitForText("Checking hooks", 5_000);
      // The list loads while the hook still holds the newer choice.
      releaseList();
      await session.waitForPane(() => f.modelListRequests.length > 0, 5_000);
      await session.waitForPane(() => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("held model query dropped reason=model_chosen"), 5_000);
      writeFileSync(gate, "");
      await session.waitForText("change refused", 10_000);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook check is still running");
      expect(scrollback).not.toContain("Switched to gemini-4-carbon");
    } finally {
      releaseList();
      writeFileSync(gate, "");
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI /model <name> still waiting for the list is dropped, with a notice, when /resume opens another chat", async () => {
    const saved = createGeminiFixture(() => textTurnResponse("SAVED_OK"));
    const first = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: saved.workspace,
      env: { ...saved.env, FX_PROVIDER: "google" },
      width: 120,
      height: 40,
    });
    try {
      await first.waitForComposer(TIMEOUT);
      await pasteCommand(first, "/model gemini-4-hydrogen high");
      await first.waitForText("Switched to gemini-4-hydrogen", TIMEOUT);
      await first.sendText("save chat");
      await first.waitForReplyAndTurnEnd("SAVED_OK", TIMEOUT);
      await first.sendText("/quit");
      expect(await first.waitForSessionEnd()).toBe(true);
    } finally {
      await first.kill();
    }

    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("RESUMED_OK"), { holdModelList: listHeld });
    const stderrPath = join(f.root, "model-query-resume-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: saved.workspace,
      env: { ...f.env, HOME: saved.home, FX_HOME: saved.fxHome, FX_PROVIDER: "google" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/model carbon");
      await session.waitForText("Loading the model list to find carbon.", 5_000);
      await session.sendText("/resume");
      await session.waitForPane((pane) => pane.includes("Saved Gemini Session") || pane.includes("save chat"), 10_000);
      await session.sendKeys("Enter");
      await session.waitForText("SAVED_OK", 10_000);
      await session.waitForPane((pane) => pane.replace(/\s+/g, " ").includes("Model not changed: the chat, provider, or sign-in changed before the model list loaded. Run /model carbon again."), 5_000);
      releaseList();
      await session.sendText("Answer in the resumed chat.");
      await session.waitForReplyAndTurnEnd("RESUMED_OK", TIMEOUT);
      expect(f.requests.at(-1)!.body.model).toBe("gemini-4-hydrogen");
      expect(await session.captureFullScrollback()).not.toContain("Switched to gemini-4-carbon");
    } finally {
      releaseList();
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI /quit with /model <name> still waiting on another instance drops it as a shutdown, not a screen switch", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("UNUSED"), { holdModelList: listHeld });
    const stderrPath = join(f.root, "model-query-quit-stderr.log");
    const tracePath = join(f.root, "model-query-quit-trace.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --instances 2`,
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "catalog" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendKeys("C-x");
      await session.waitForText("enter switch", 10_000);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForPane((pane) => pane.includes("fx 2/2") && !pane.includes("enter switch"), 15_000);
      await session.waitForComposer(15_000);
      await session.sendText("/model carbon");
      await session.waitForText("Loading the model list to find carbon.", 5_000);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
    } finally {
      releaseList();
      await session.kill();
    }
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("held model query dropped reason=shutdown");
    expect(trace).not.toContain("reason=screen_changed");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI /model <name> says nothing about loading when no list load can start, and switches at once", async () => {
    const gateway = startHeldGateway({ fail: true });
    const f = createGeminiFixture(() => textTurnResponse("UNUSED"));
    const stderrPath = join(f.root, "model-query-backoff-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, GEMINI_API_KEY: undefined, ...gateway.env },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await pasteCommand(session, "/model custom/first");
      await session.waitForText("Switched to custom/first", 10_000);
      const lists = gateway.seen.modelLists;
      expect(lists).toBeGreaterThan(0);
      // The failed list waits out its retry backoff, so no load starts now.
      await pasteCommand(session, "/model custom/second");
      await session.waitForText("Switched to custom/second", 10_000);
      expect(gateway.seen.modelLists).toBe(lists);
      expect(await session.captureFullScrollback()).not.toContain("Loading the model list to find custom/second.");
    } finally {
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI /model <name> typed while Google's list fails resolves against the built-in list once the load ends", async () => {
    let releaseList!: () => void;
    const listHeld = new Promise<void>((resolve) => (releaseList = resolve));
    const f = createGeminiFixture(() => textTurnResponse("CARBON_OK"), { holdModelList: listHeld, modelListStatus: 500 });
    const stderrPath = join(f.root, "model-query-refused-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google" },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/model carbon");
      releaseList();
      await session.waitForText("Switched to gemini-4-carbon", TIMEOUT);
      await session.sendText("Answer on carbon.");
      await session.waitForReplyAndTurnEnd("CARBON_OK", TIMEOUT);
      expect(f.requests.at(-1)!.body.model).toBe("gemini-4-carbon");
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
    } finally {
      releaseList();
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("TUI trace names google as each call's provider and keeps the gateway kind", async () => {
    const f = createGeminiFixture(() => textTurnResponse("GOOGLE_TRACE_OK"));
    const stderrPath = join(f.root, "google-trace-stderr.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: f.workspace,
      env: { ...f.env, FX_PROVIDER: "google", TMPDIR: f.root },
      stderrPath,
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Say the trace is fine.");
      await session.waitForReplyAndTurnEnd("GOOGLE_TRACE_OK", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      await session.sendText("/trace");
      const report = await waitForNewTraceReport(f.root);
      const calls = report.all("network_call").filter((call) => call.model === DEFAULT_MODEL);
      expect(calls.length).toBeGreaterThan(0);
      for (const call of calls) expect(call).toMatchObject({ kind: "gateway", provider: "google" });

      await session.sendText("/quit");
      expect(await session.waitForSessionEnd()).toBe(true);
    } finally {
      await session.kill();
    }
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  }, TIMEOUT);
});
